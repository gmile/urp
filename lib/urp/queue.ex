defmodule URP.Queue do
  @moduledoc false

  # Jobs waiting for a connection, and connections waiting for a job. A job is
  # handed to the connection that has waited longest whose `soffice` is free
  # across the cluster, which answers its caller directly. A job whose caller
  # has stopped waiting is dropped unrun.

  use GenServer

  alias URP.Lease

  @type job :: %{fun: (URP.Connection.t() -> term()), deadline: timeout(), timeout: timeout()}

  @spec start_link(GenServer.name()) :: GenServer.on_start()
  def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)

  @doc "Tell `queue` that the calling connection can take a job on `soffice_id`."
  @spec ready(GenServer.server(), Lease.soffice_id()) :: :ok
  def ready(queue, soffice_id \\ make_ref()),
    do: GenServer.cast(queue, {:ready, soffice_id, self()})

  # Synchronous so an idle connection is guaranteed removed before reconnecting.
  @doc "Tell `queue` that the calling connection dropped and is no longer busy."
  @spec release(GenServer.server()) :: :ok
  def release(queue) do
    GenServer.call(queue, {:release, self()})
  catch
    :exit, _ -> :ok
  end

  @doc "Release the calling connection and put an unstarted job back at the front of `queue`."
  @spec requeue(GenServer.server(), GenServer.from(), job()) :: :ok
  def requeue(queue, from, job), do: GenServer.cast(queue, {:requeue, self(), from, job})

  @doc "The moment, on the monotonic clock, at which a wait of `timeout` ends."
  @spec deadline(timeout()) :: timeout()
  def deadline(:infinity), do: :infinity
  def deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  @spec expired?(timeout()) :: boolean()
  def expired?(:infinity), do: false
  def expired?(deadline), do: System.monotonic_time(:millisecond) > deadline

  @impl GenServer
  def init(nil) do
    {:ok,
     %{
       jobs: :queue.new(),
       ready: [],
       held: %{},
       monitors: %{},
       watching: %{},
       waiting_sids: %{},
       yielded: %{},
       retrying: false
     }}
  end

  @impl GenServer
  def handle_call({:run, job}, from, state) do
    {:noreply, dispatch(%{state | jobs: :queue.in({from, job}, state.jobs)})}
  end

  def handle_call({:release, pid}, _from, state) do
    ready = Enum.reject(state.ready, &match?({^pid, _}, &1))
    {:reply, :ok, %{state | ready: ready} |> release_held(pid) |> dispatch()}
  end

  @impl GenServer
  def handle_cast({:ready, sid, pid}, state) do
    state = release_held(state, pid)
    monitors = Map.put_new_lazy(state.monitors, pid, fn -> Process.monitor(pid) end)
    ready = Enum.reject(state.ready, &match?({^pid, _}, &1)) ++ [{pid, sid}]
    {:noreply, dispatch(%{state | ready: ready, monitors: monitors})}
  end

  def handle_cast({:requeue, pid, from, job}, state) do
    state = release_held(state, pid)
    {:noreply, dispatch(%{state | jobs: :queue.in_r({from, job}, state.jobs)})}
  end

  @impl GenServer
  def handle_info({:lease_released, _sid}, state), do: {:noreply, dispatch(state)}

  def handle_info({:unyield, sid}, state),
    do: {:noreply, dispatch(%{state | yielded: Map.delete(state.yielded, sid)})}

  def handle_info(:retry_dispatch, state),
    do: {:noreply, dispatch(%{state | retrying: false})}

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    cond do
      state.monitors[pid] == ref ->
        ready = Enum.reject(state.ready, &match?({^pid, _}, &1))

        held =
          case Map.pop(state.held, pid) do
            {nil, held} ->
              held

            {{_sid, from, started}, held} ->
              GenServer.reply(from, {{:error, URP.Error.exception(reason: :closed)}, started})
              held
          end

        state = %{state | ready: ready, held: held, monitors: Map.delete(state.monitors, pid)}
        {:noreply, dispatch(state, pid)}

      state.watching[pid] == ref ->
        {:noreply, dispatch(%{state | watching: Map.delete(state.watching, pid)}, pid)}

      true ->
        {:noreply, state}
    end
  end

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
