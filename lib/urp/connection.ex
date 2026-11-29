defmodule URP.Connection do
  @moduledoc false

  # A TCP connection to soffice and the process that owns it.
  #
  # soffice cannot be interrupted: it finishes every call it was sent and keeps
  # what it made until told to let go. So each connection runs jobs to the end
  # in its own process, releases all non-bootstrapped UNO refs afterwards, and
  # traps exits to finish any in-flight job on shutdown.

  use GenServer, shutdown: 30_000

  alias URP.Pool
  alias URP.Protocol, as: P

  require Logger

  @type t :: %__MODULE__{
          sock: :gen_tcp.socket(),
          tid: binary(),
          context: String.t() | nil,
          service_manager: String.t() | nil,
          desktop: String.t() | nil,
          silence: timeout(),
          deadline: timeout(),
          chunk_size: pos_integer()
        }

  defstruct [
    :sock,
    :tid,
    :context,
    :service_manager,
    :desktop,
    :silence,
    :chunk_size,
    deadline: :infinity
  ]

  @interface "com.sun.star.uno.XInterface"

  # Per-job mutable state that must survive a raise partway through: reader
  # caches, known interfaces / UNO refcounts, and socket failure / dirty flags.
  defp state, do: Process.get(__MODULE__)
  defp update(fun), do: Process.put(__MODULE__, fun.(state()))

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  ## Inside a job

  @spec call(t(), String.t(), String.t(), byte(), [{P.type(), term()}], returns) :: term()
        when returns: P.type() | [P.type()]
  def call(conn, oid, interface, function, args, returns) do
    query_interface(conn, oid, interface)
    conn |> invoke(oid, interface, function, args) |> read(returns)
  end

  @spec failed?() :: boolean()
  def failed?, do: state().failure != nil

  @spec checkpoint(t()) :: :ok
  def checkpoint(conn), do: if(Pool.expired?(conn.deadline), do: throw(:abandoned), else: :ok)

  ## Callbacks

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    send(self(), {:connect, 1})
    {:ok, opts |> Map.new() |> Map.merge(%{address: nil, conn: nil})}
  end

  @impl GenServer
  def terminate(_reason, %{conn: %__MODULE__{sock: sock}}), do: :gen_tcp.close(sock)
  def terminate(_reason, _data), do: :ok

  @impl GenServer
  def handle_info({:connect, attempt}, %{conn: nil} = data) do
    address = address(data.host, data.index)
    formatted = if is_tuple(address), do: List.to_string(:inet.ntoa(address)), else: address

    case connect(address, data) do
      {:ok, conn} ->
        send(self(), :ready)
        {:noreply, %{data | conn: conn, address: formatted}}

      {:error, reason} ->
        delay = min(data.backoff_initial * Integer.pow(2, min(attempt - 1, 30)), data.backoff_max)
        meta = %{host: data.host, address: formatted, port: data.port, reason: reason}
        :telemetry.execute([:urp, :connection, :retry], %{attempt: attempt, delay: delay}, meta)

        Logger.warning(
          "URP connection failed (attempt #{attempt}, retry in #{delay}ms): #{reason}",
          Map.to_list(Map.delete(meta, :reason))
        )

        Process.send_after(self(), {:connect, attempt + 1}, delay)
        {:noreply, data}
    end
  end

  def handle_info(:ready, %{conn: %__MODULE__{} = conn} = data) do
    case :inet.setopts(conn.sock, active: :once) do
      :ok ->
        Pool.ready(data.pool, conn.context)
        {:noreply, data}

      {:error, _} ->
        {:noreply, drop(data)}
    end
  end

  def handle_info({:tcp_closed, sock}, %{conn: %__MODULE__{sock: sock}} = data),
    do: {:noreply, drop(data)}

  def handle_info({tag, sock, _}, %{conn: %__MODULE__{sock: sock}} = data)
      when tag in [:tcp, :tcp_error],
      do: {:noreply, drop(data)}

  def handle_info({:job, from, job}, %{conn: %__MODULE__{} = conn} = data) do
    cond do
      Pool.expired?(job.deadline) ->
        send(self(), :ready)
        {:noreply, data}

      take_passive(conn.sock) != :ok ->
        Pool.requeue(data.pool, from, job)
        {:noreply, reconnect(data)}

      true ->
        started = System.monotonic_time()

        silence =
          if is_integer(job.timeout),
            do: max(job.timeout, data.drain_timeout),
            else: data.drain_timeout

        run_conn = %{conn | silence: silence, deadline: job.deadline}
        {fate, result} = attempt(run_conn, fn -> job.fun.(run_conn) end)

        GenServer.reply(from, {result, started})
        if Pool.expired?(job.deadline), do: report_drain(data, job.deadline, fate, result)

        if fate == :keep do
          send(self(), :ready)
          {:noreply, data}
        else
          {:noreply, drop(data)}
        end
    end
  end

  def handle_info({:job, from, job}, data) do
    Pool.requeue(data.pool, from, job)
    {:noreply, data}
  end

  def handle_info(_message, data), do: {:noreply, data}

  defp drop(data) do
    Pool.release(data.pool)
    reconnect(data)
  end

  defp reconnect(data) do
    :gen_tcp.close(data.conn.sock)
    send(self(), {:connect, 1})
    %{data | conn: nil}
  end

  defp take_passive(sock) do
    case :inet.setopts(sock, active: false) do
      :ok ->
        receive do
          {:tcp_closed, ^sock} -> :dead
          {tag, ^sock, _} when tag in [:tcp, :tcp_error] -> :dead
        after
          0 -> :ok
        end

      {:error, _} ->
        :dead
    end
  end

  @spec address(String.t(), non_neg_integer()) :: :inet.ip_address() | String.t()
  def address(host, index) do
    charlist = String.to_charlist(host)

    with {:error, _} <- :inet.getaddrs(charlist, :inet),
         {:error, _} <- :inet.getaddrs(charlist, :inet6) do
      host
    else
      {:ok, addresses} ->
        addresses = addresses |> Enum.uniq() |> Enum.sort()
        Enum.at(addresses, rem(index, length(addresses)))
    end
  end

  defp connect(address, data) do
    Process.put(__MODULE__, %{
      reader: P.reader(),
      refs: %{},
      base_refs: %{},
      failure: nil,
      dirty: false
    })

    socket_opts = [
      :binary,
      active: false,
      nodelay: true,
      send_timeout: data.send_timeout,
      send_timeout_close: true
    ]

    target = if is_tuple(address), do: address, else: String.to_charlist(address)

    case :gen_tcp.connect(target, data.port, socket_opts, data.connect_timeout) do
      {:ok, sock} ->
        conn = %__MODULE__{
          sock: sock,
          tid: :crypto.strong_rand_bytes(20),
          silence: data.connect_timeout,
          chunk_size: data.chunk_size
        }

        case attempt(conn, fn -> bootstrap(conn, data.settings) end) do
          {:keep, {:ok, conn}} ->
            {:ok, conn}

          {_fate, {:error, error}} ->
            :gen_tcp.close(sock)
            {:error, "handshake failed: #{Exception.message(error)}"}
        end

      {:error, reason} ->
        {:error, "connection failed: #{Exception.message(URP.Error.exception(reason: reason))}"}
    end
  end

  ## Jobs

  defp attempt(conn, fun) do
    result = fun.()
    {release_refs(conn), {:ok, result}}
  rescue
    e in URP.Error ->
      if e.reason in [:uno, :io] and not state().dirty do
        {release_refs(conn), {:error, e}}
      else
        {:drop, {:error, state().failure || e}}
      end
  catch
    :throw, :abandoned ->
      {release_refs(conn), {:error, URP.Error.exception(reason: :timeout)}}

    kind, reason ->
      Logger.error(Exception.format(kind, reason, __STACKTRACE__))
      {:drop, {:error, URP.Error.exception(reason: :protocol_error)}}
  end

  # Send one-way `release` frames for every UNO reference acquired past `base_refs`.
  defp release_refs(conn) do
    %{refs: refs, base_refs: base, failure: failure} = state()

    if is_nil(failure) do
      frames =
        for {{oid, interface}, count} <- refs,
            extra = count - Map.get(base, {oid, interface}, 0),
            extra > 0,
            _ <- 1..extra do
          P.header(2, interface, oid, conn.tid)
        end

      if frames != [], do: send_block(conn.sock, frames, length(frames))
      update(&%{&1 | refs: base})
    end

    :keep
  rescue
    URP.Error -> :drop
  end

  defp report_drain(data, deadline, fate, result) do
    overrun = System.monotonic_time(:millisecond) - deadline

    :telemetry.execute(
      [:urp, :connection, :drain],
      %{duration: System.convert_time_unit(overrun, :millisecond, :native)},
      %{
        host: data.host,
        address: data.address,
        port: data.port,
        result: if(fate == :keep, do: :ok, else: result)
      }
    )
  end

  ## Calls

  defp query_interface(_conn, _oid, @interface), do: :ok

  defp query_interface(conn, oid, interface) do
    if not is_map_key(state().refs, {oid, interface}) do
      if conn |> invoke(oid, @interface, 0, type: interface) |> read(:any) == nil do
        raise URP.Error, reason: :uno, message: "queryInterface returned void for #{interface}"
      end

      update(&%{&1 | refs: Map.put_new(&1.refs, {oid, interface}, 0)})
    end

    :ok
  end

  defp invoke(conn, oid, interface, function, args) do
    send_block(conn.sock, P.request(function, interface, oid, conn.tid, args), 1)
    await_reply(conn)
  rescue
    e in URP.Error ->
      if e.reason not in [:uno, :io] do
        :gen_tcp.close(conn.sock)
        update(&%{&1 | failure: &1.failure || e})
      end

      reraise e, __STACKTRACE__
  end

  defp read(body, returns) when is_list(returns) do
    {values, <<>>} = Enum.map_reduce(returns, body, &decode_return/2)
    values
  end

  defp read(body, returns), do: body |> read([returns]) |> hd()

  defp decode_return(:any, rest) do
    {value, interface, rest, reader} = P.decode_any(rest, state().reader)
    update(&%{&1 | reader: reader})
    if is_binary(value) and is_binary(interface), do: track_ref(value, interface)
    {value, rest}
  end

  defp decode_return(type, rest) do
    {value, rest, reader} = P.decode(type, rest, state().reader)
    update(&%{&1 | reader: reader})
    with {:interface, interface} when is_binary(value) <- type, do: track_ref(value, interface)
    {value, rest}
  end

  defp track_ref(oid, interface) do
    update(&%{&1 | refs: Map.update(&1.refs, {oid, interface}, 1, fn n -> n + 1 end)})
  end

  defp await_reply(conn) do
    conn
    |> recv_messages()
    |> Enum.drop_while(&match?({:request, 2}, &1))
    |> case do
      [{:reply, body}] ->
        body

      [{:exception, message}] ->
        raise URP.Error, reason: :uno, message: message

      [{:dirty_exception, message}] ->
        update(&%{&1 | dirty: true})
        raise URP.Error, reason: :uno, message: message

      [] ->
        await_reply(conn)
    end
  end

  defp max_frame_size(conn), do: max(32 * 1024 * 1024, conn.chunk_size + 1024)

  @doc false
  @spec send_block(:gen_tcp.socket(), iodata(), pos_integer()) :: :ok
  def send_block(sock, payload, count \\ 1) do
    case :gen_tcp.send(sock, P.encode_block(payload, count)) do
      :ok -> :ok
      {:error, reason} -> raise URP.Error, reason: reason
    end
  end

  @doc false
  @spec recv_block(:gen_tcp.socket(), timeout(), pos_integer()) :: {pos_integer(), binary()}
  def recv_block(sock, timeout, max_size \\ 32 * 1024 * 1024) do
    header = recv_bytes(sock, 8, timeout)

    case P.decode_header(header, max_size) do
      {:ok, size, count} ->
        {count, recv_bytes(sock, size, timeout)}

      :error ->
        raise URP.Error,
          reason: :protocol_error,
          message: "unreadable URP block header #{inspect(header)}"
    end
  end

  defp recv_bytes(sock, size, timeout) do
    case :gen_tcp.recv(sock, size, timeout) do
      {:ok, payload} -> payload
      {:error, reason} -> raise URP.Error, reason: reason
    end
  end

  defp recv_messages(conn) do
    {count, payload} = recv_block(conn.sock, conn.silence, max_frame_size(conn))
    {messages, reader} = P.decode_block(payload, count, state().reader)
    update(&%{&1 | reader: reader})
    messages
  end

  defp recv_message(conn) do
    [message] = recv_messages(conn)
    message
  end

  ## Handshake and bootstrap

  defp bootstrap(conn, settings) do
    handshake(conn)

    context =
      conn |> invoke("StarOffice.ComponentContext", @interface, 0, type: @interface) |> read(:any)

    service_manager =
      call(
        conn,
        context,
        "com.sun.star.uno.XComponentContext",
        4,
        [],
        {:interface, "com.sun.star.lang.XMultiComponentFactory"}
      )

    desktop =
      call(
        conn,
        service_manager,
        "com.sun.star.lang.XMultiComponentFactory",
        3,
        [
          {:string, "com.sun.star.frame.Desktop"},
          {{:interface, "com.sun.star.uno.XComponentContext"}, context}
        ],
        {:interface, @interface}
      )

    conn = %{conn | context: context, service_manager: service_manager, desktop: desktop}
    query_interface(conn, desktop, "com.sun.star.frame.XComponentLoader")
    update(&%{&1 | base_refs: &1.refs})
    if settings != [], do: URP.Bridge.apply_settings(conn, settings)
    conn
  end

  # Both sides open with protocol-properties (function 4) and a nonce; our
  # lowest possible nonce lets soffice win and commit its properties (function 5).
  defp handshake(conn) do
    {:request, 4} = recv_message(conn)

    send_block(
      conn.sock,
      [
        P.header(
          4,
          "com.sun.star.bridge.XProtocolProperties",
          "UrpProtocolProperties",
          ".UrpProtocolPropertiesTid"
        ),
        <<-2_147_483_648::32-signed>>
      ],
      1
    )

    {:reply, <<0::32>>} = recv_message(conn)
    send_block(conn.sock, <<0x80, 1::32-signed>>, 1)
    {:request, 5} = recv_message(conn)
    send_block(conn.sock, <<0x80>>, 1)
  end
end
