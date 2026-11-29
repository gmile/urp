defmodule URP.Pool do
  @moduledoc false

  # Pool supervisor (`:one_for_all` over a `DynamicSupervisor` of connections
  # and this queue/endpoint manager). Resolves `:host` DNS, reconciles live
  # connections against desired targets (`:auto` or fixed `pool_size`), and
  # dispatches queued jobs to idle connections whose `soffice` is free across
  # the cluster.

  use GenServer

  alias URP.{Connection, Lease}

  @default_timeout 120_000
  @scalar {:or, [:boolean, :integer, :string]}

  @options NimbleOptions.new!(
             name: [type: :any, doc: "Registered name (`t:GenServer.name/0`). Defaults to `URP`."],
             host: [type: :string, default: "localhost", doc: "Hostname or IP of `soffice`."],
             port: [type: :pos_integer, default: 2002, doc: "TCP port of `soffice`."],
             pool_size: [
               type: {:or, [{:in, [:auto]}, :pos_integer]},
               default: 1,
               doc:
                 "Connections in the pool, or `:auto` for one per resolved DNS address (updated dynamically)."
             ],
             dns_refresh_interval: [
               type: {:or, [{:in, [:infinity]}, :pos_integer]},
               default: 5_000,
               doc: "Interval (ms) to re-resolve `:host` DNS and reconcile connections."
             ],
             max_queue_size: [
               type: {:or, [{:in, [:infinity]}, :non_neg_integer]},
               default: :infinity,
               doc: "Maximum waiting callers queued before rejecting new ones with `:overloaded`."
             ],
             chunk_size: [type: :pos_integer, default: 1024 * 1024, doc: "Bytes read per chunk."],
             connect_timeout: [type: :timeout, default: 5_000, doc: "Connect + handshake ms."],
             send_timeout: [type: :timeout, default: 120_000, doc: "TCP send timeout (ms)."],
             drain_timeout: [type: :timeout, default: 300_000, doc: "Max drain silence (ms)."],
             backoff_initial: [type: :pos_integer, default: 500, doc: "Initial retry delay (ms)."],
             backoff_max: [type: :pos_integer, default: 5_000, doc: "Max retry delay (ms)."],
             settings: [
               type: {:list, {:tuple, [:string, :string, @scalar]}},
               default: [],
               doc: "`{path, property, value}` UNO settings applied once on connect."
             ]
           )

  @type target :: :inet.ip_address() | String.t()
  @type job :: %{fun: (Connection.t() -> term()), deadline: timeout(), timeout: timeout()}

  @type status :: %{
          connections: non_neg_integer(),
          connected: non_neg_integer(),
          ready: non_neg_integer(),
          busy: non_neg_integer(),
          queued: non_neg_integer()
        }

  def options_schema, do: @options

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts = NimbleOptions.validate!(opts, @options)
    {name, opts} = Keyword.pop!(opts, :name)

    children = [
      %{
        id: :queue,
        start: {GenServer, :start_link, [__MODULE__, {:supervised, opts}, [name: name]]}
      },
      %{
        id: :connections,
        start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one]]},
        type: :supervisor
      }
    ]

    Supervisor.start_link(children, strategy: :one_for_all)
  end

  @spec run(GenServer.server(), atom(), keyword(), (Connection.t() -> result)) ::
          {:ok, result} | {:error, URP.Error.t()}
        when result: term()
  def run(pool, operation, opts, fun) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    meta = %{operation: operation, pool: pool}

    :telemetry.span([:urp, :call], meta, fn ->
      requested = System.monotonic_time()
      job = %{fun: fun, deadline: deadline(timeout), timeout: timeout}

      {result, measurements} =
        try do
          case GenServer.call(pool, {:run, job}, timeout) do
            {:rejected, error} ->
              {{:error, error}, %{}}

            {result, started} ->
              finished = System.monotonic_time()
              {result, %{queue_time: started - requested, service_time: finished - started}}
          end
        catch
          :exit, {:timeout, _} -> {{:error, URP.Error.exception(reason: :timeout)}, %{}}
          :exit, _ -> {{:error, URP.Error.exception(reason: :unavailable)}, %{}}
        end

      {result, measurements, Map.put(meta, :result, elem(result, 0))}
    end)
  end

  @spec status(GenServer.server(), keyword()) :: {:ok, status()} | {:error, URP.Error.t()}
  def status(pool, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    {:ok, GenServer.call(pool, :status, timeout)}
  catch
    :exit, {:timeout, _} -> {:error, URP.Error.exception(reason: :timeout)}
    :exit, _ -> {:error, URP.Error.exception(reason: :unavailable)}
  end

  @spec register(GenServer.server(), target()) :: :ok
  def register(pool, target), do: GenServer.cast(pool, {:register, self(), target})

  @spec ready(GenServer.server(), Lease.soffice_id()) :: :ok
  def ready(pool, sid \\ make_ref()), do: GenServer.cast(pool, {:ready, sid, self()})

  # Synchronous so an idle connection is guaranteed removed before reconnecting.
  @spec release(GenServer.server()) :: :ok
  def release(pool) do
    GenServer.call(pool, {:release, self()})
  catch
    :exit, _ -> :ok
  end

  @spec requeue(GenServer.server(), GenServer.from(), job()) :: :ok
  def requeue(pool, from, job), do: GenServer.cast(pool, {:requeue, self(), from, job})

  @spec deadline(timeout()) :: timeout()
  def deadline(:infinity), do: :infinity
  def deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  @spec expired?(timeout()) :: boolean()
  def expired?(:infinity), do: false
  def expired?(deadline), do: System.monotonic_time(:millisecond) > deadline

  @doc false
  @spec resolve(String.t()) :: {:ok, [:inet.ip_address(), ...]} | :error
  def resolve(host) do
    charlist = String.to_charlist(host)

    case :inet.parse_address(charlist) do
      {:ok, ip} ->
        {:ok, [ip]}

      {:error, _} ->
        with {:error, _} <- :inet.getaddrs(charlist, :inet),
             {:error, _} <- :inet.getaddrs(charlist, :inet6) do
          :error
        else
          {:ok, [_ | _] = addrs} -> {:ok, addrs |> Enum.uniq() |> Enum.sort()}
          {:ok, []} -> :error
        end
    end
  end

  @doc false
  @spec desired_targets([target(), ...], :auto | pos_integer(), %{target() => non_neg_integer()}) ::
          %{target() => pos_integer()}
  def desired_targets(addrs, :auto, _current), do: Map.new(addrs, &{&1, 1})

  def desired_targets(addrs, size, current) when is_integer(size) do
    base = div(size, length(addrs))
    extra = rem(size, length(addrs))

    addrs
    |> Enum.sort_by(&{if(Map.get(current, &1, 0) > base, do: 0, else: 1), &1})
    |> Enum.with_index()
    |> Map.new(fn {addr, i} -> {addr, base + if(i < extra, do: 1, else: 0)} end)
    |> Map.reject(fn {_addr, count} -> count == 0 end)
  end

  ## Callbacks

  @impl GenServer
  def init({:supervised, opts}) do
    {pool_opts, conn_opts} =
      Keyword.split(opts, [:pool_size, :max_queue_size, :dns_refresh_interval])

    state = new_state([conn_opts: conn_opts, host: Keyword.fetch!(conn_opts, :host)] ++ pool_opts)
    {:ok, state, {:continue, :start}}
  end

  def init(opts),
    do: {:ok, new_state(max_queue_size: Keyword.get(opts || [], :max_queue_size, :infinity))}

  defp new_state(overrides) do
    Map.merge(
      %{
        conn_sup: nil,
        conn_opts: [],
        host: nil,
        pool_size: 1,
        dns_refresh_interval: :infinity,
        dns_timer: nil,
        addrs: nil,
        resolving: false,
        endpoints: %{},
        retired: %{},
        max_queue_size: :infinity,
        jobs: :queue.new(),
        ready: [],
        held: %{},
        monitors: %{},
        watching: %{},
        waiting_sids: %{},
        yielded: %{},
        retrying: false
      },
      Map.new(overrides)
    )
  end

  @impl GenServer
  def handle_continue(:start, state) do
    [sup | _] = Process.get(:"$ancestors")

    {:connections, conn_sup, :supervisor, _} =
      List.keyfind(Supervisor.which_children(sup), :connections, 0)

    state = %{state | conn_sup: conn_sup}

    case :inet.parse_address(String.to_charlist(state.host)) do
      {:ok, ip} ->
        {:noreply, reconcile(%{state | addrs: [ip], dns_refresh_interval: :infinity}, [ip])}

      {:error, _} ->
        {:noreply, trigger_resolve(state)}
    end
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    live_jobs = :queue.filter(&live_job?/1, state.jobs)
    ready = length(state.ready)
    busy = map_size(state.held)
    connected = ready + busy

    status = %{
      connections: max(map_size(state.endpoints), connected),
      connected: connected,
      ready: ready,
      busy: busy,
      queued: :queue.len(live_jobs)
    }

    {:reply, status, %{state | jobs: live_jobs}}
  end

  def handle_call({:run, job}, from, state) do
    state = dispatch(%{state | jobs: :queue.in({from, job}, state.jobs)})

    if state.max_queue_size != :infinity and :queue.len(state.jobs) > state.max_queue_size do
      {{:value, {^from, ^job}}, jobs} = :queue.out_r(state.jobs)
      state = %{state | jobs: jobs}
      state = if :queue.is_empty(jobs), do: sync_watches(state, [], nil), else: state
      {:reply, {:rejected, URP.Error.exception(reason: :overloaded)}, state}
    else
      {:noreply, state}
    end
  end

  def handle_call({:release, pid}, _from, state) do
    {:reply, :ok,
     %{state | ready: drop_ready(state.ready, pid)} |> release_held(pid) |> dispatch()}
  end

  @impl GenServer
  def handle_cast({:register, pid, target}, state) do
    if is_nil(state.conn_sup) or is_map_key(state.endpoints, pid) or
         is_map_key(state.retired, pid) do
      {:noreply, state}
    else
      state = track_endpoint(state, pid, target)
      {:noreply, if(state.addrs, do: reconcile(state, state.addrs), else: state)}
    end
  end

  def handle_cast({:ready, sid, pid}, state) do
    state = release_held(state, pid)

    if is_nil(state.conn_sup) or is_map_key(state.endpoints, pid) do
      ready = drop_ready(state.ready, pid) ++ [{pid, sid}]
      {:noreply, dispatch(%{state | ready: ready, monitors: monitor(state.monitors, pid)})}
    else
      {:noreply, dispatch(state)}
    end
  end

  def handle_cast({:requeue, pid, from, job}, state) do
    state = release_held(state, pid)
    {:noreply, dispatch(%{state | jobs: :queue.in_r({from, job}, state.jobs)})}
  end

  @impl GenServer
  def handle_info(:refresh_dns, %{conn_sup: sup} = state) when is_pid(sup),
    do: {:noreply, trigger_resolve(state)}

  def handle_info(:refresh_dns, state), do: {:noreply, state}

  def handle_info({:dns_resolved, result}, state) do
    state = %{state | resolving: false}

    state =
      case result do
        {:ok, addrs} -> reconcile(%{state | addrs: addrs}, addrs)
        :error when map_size(state.endpoints) == 0 -> reconcile(state, [state.host])
        :error -> state
      end

    {:noreply, schedule_dns_refresh(state)}
  end

  def handle_info({:lease_released, _sid}, state), do: {:noreply, dispatch(state)}

  def handle_info({:unyield, sid}, state),
    do: {:noreply, dispatch(%{state | yielded: Map.delete(state.yielded, sid)})}

  def handle_info(:retry_dispatch, state),
    do: {:noreply, dispatch(%{state | retrying: false})}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    cond do
      state.monitors[pid] == ref ->
        held =
          case Map.pop(state.held, pid) do
            {nil, held} ->
              held

            {{_sid, from, started}, held} ->
              GenServer.reply(from, {{:error, URP.Error.exception(reason: :closed)}, started})
              held
          end

        state = %{
          state
          | ready: drop_ready(state.ready, pid),
            held: held,
            endpoints: Map.delete(state.endpoints, pid),
            retired: Map.delete(state.retired, pid),
            monitors: Map.delete(state.monitors, pid)
        }

        {:noreply, dispatch(state, pid)}

      state.watching[pid] == ref ->
        {:noreply, dispatch(%{state | watching: Map.delete(state.watching, pid)}, pid)}

      true ->
        {:noreply, state}
    end
  end

  ## Endpoint reconciliation

  defp trigger_resolve(%{resolving: true} = state), do: state

  defp trigger_resolve(state) do
    pool = self()
    host = state.host
    Task.start(fn -> send(pool, {:dns_resolved, resolve(host)}) end)
    %{state | resolving: true}
  end

  defp schedule_dns_refresh(%{dns_refresh_interval: :infinity} = state), do: state

  defp schedule_dns_refresh(state) do
    if state.dns_timer, do: Process.cancel_timer(state.dns_timer)
    %{state | dns_timer: Process.send_after(self(), :refresh_dns, state.dns_refresh_interval)}
  end

  defp reconcile(state, addrs) do
    by_addr = Enum.group_by(state.endpoints, &elem(&1, 1), &elem(&1, 0))
    counts = Map.new(by_addr, fn {addr, pids} -> {addr, length(pids)} end)
    desired = desired_targets(addrs, state.pool_size, counts)

    # Retire removed/surplus endpoints first, preferring idle over busy connections.
    state =
      for {addr, pids} <- by_addr,
          drop = length(pids) - Map.get(desired, addr, 0),
          drop > 0,
          pid <-
            pids
            |> Enum.sort_by(&if(is_map_key(state.held, &1), do: 1, else: 0))
            |> Enum.take(drop),
          reduce: state do
        acc -> retire_endpoint(acc, pid)
      end

    for {addr, want} <- desired,
        add = want - Map.get(counts, addr, 0),
        add > 0,
        _ <- 1..add,
        reduce: state do
      acc -> start_endpoint(acc, addr)
    end
  end

  defp start_endpoint(state, target) do
    case DynamicSupervisor.start_child(
           state.conn_sup,
           {Connection, [pool: self(), target: target] ++ state.conn_opts}
         ) do
      {:ok, pid} -> track_endpoint(state, pid, target)
      _ -> state
    end
  catch
    :exit, _ -> state
  end

  defp track_endpoint(state, pid, target) do
    %{
      state
      | endpoints: Map.put(state.endpoints, pid, target),
        monitors: monitor(state.monitors, pid)
    }
  end

  defp retire_endpoint(state, pid) do
    send(pid, :retire)

    %{
      state
      | ready: drop_ready(state.ready, pid),
        endpoints: Map.delete(state.endpoints, pid),
        retired: Map.put(state.retired, pid, true)
    }
  end

  defp monitor(monitors, pid), do: Map.put_new_lazy(monitors, pid, fn -> Process.monitor(pid) end)
  defp drop_ready(ready, pid), do: Enum.reject(ready, &match?({^pid, _}, &1))

  ## Queue dispatch

  defp dispatch(state, dead \\ nil) do
    case :queue.out(state.jobs) do
      {:empty, _} ->
        sync_watches(state, [], dead)

      {{:value, item}, jobs} ->
        if not live_job?(item) do
          dispatch(%{state | jobs: jobs}, dead)
        else
          case take_ready(state.ready, [], state.yielded, []) do
            {:ok, pid, sid, ready} ->
              {from, job} = item
              send(pid, {:job, from, job})
              held = Map.put(state.held, pid, {sid, from, System.monotonic_time()})
              dispatch(%{state | jobs: jobs, ready: ready, held: held}, dead)

            {:none, ready, blocked} ->
              live_jobs = :queue.filter(&live_job?/1, :queue.in_r(item, jobs))
              sync_watches(%{state | jobs: live_jobs, ready: ready}, blocked, dead)
          end
        end
    end
  end

  defp live_job?({{caller, _}, job}),
    do: not expired?(job.deadline) and (node(caller) != node() or Process.alive?(caller))

  defp take_ready([], seen, _yielded, blocked), do: {:none, Enum.reverse(seen), blocked}

  defp take_ready([{pid, sid} = entry | rest], seen, yielded, blocked) do
    cond do
      not Process.alive?(pid) ->
        take_ready(rest, seen, yielded, blocked)

      is_map_key(yielded, sid) ->
        take_ready(rest, [entry | seen], yielded, blocked)

      true ->
        case Lease.acquire(sid, pid) do
          :ok -> {:ok, pid, sid, Enum.reverse(seen, rest)}
          {:busy, holder} -> take_ready(rest, [entry | seen], yielded, [{sid, holder} | blocked])
        end
    end
  end

  defp release_held(state, pid) do
    case Map.pop(state.held, pid) do
      {nil, _} ->
        state

      {{sid, _from, _started}, held} ->
        state = %{state | held: held}

        case Lease.release(sid, pid) do
          :none ->
            state

          _ when is_map_key(state.yielded, sid) ->
            state

          where ->
            if where == :local,
              do: send(self(), {:unyield, sid}),
              else: Process.send_after(self(), {:unyield, sid}, 5)

            %{state | yielded: Map.put(state.yielded, sid, true)}
        end
    end
  end

  defp sync_watches(state, blocked, dead) do
    sids = Map.new(blocked, fn {sid, _} -> {sid, true} end)

    {holders, retry?} =
      Enum.reduce(blocked, {%{}, false}, fn
        {_, pid}, {h, r} when is_pid(pid) and pid != dead ->
          if node(pid) != node() or Process.alive?(pid),
            do: {Map.put(h, pid, true), r},
            else: {h, true}

        _, {h, _} ->
          {h, true}
      end)

    for {sid, _} <- state.waiting_sids, not is_map_key(sids, sid), do: Lease.unwatch(sid)
    for {sid, _} <- sids, not is_map_key(state.waiting_sids, sid), do: Lease.watch(sid)

    for {pid, ref} <- state.watching,
        not is_map_key(holders, pid),
        do: Process.demonitor(ref, [:flush])

    watching =
      Map.new(holders, fn {pid, _} -> {pid, state.watching[pid] || Process.monitor(pid)} end)

    if retry? and not state.retrying, do: Process.send_after(self(), :retry_dispatch, 10)
    %{state | watching: watching, waiting_sids: sids, retrying: state.retrying or retry?}
  end
end
