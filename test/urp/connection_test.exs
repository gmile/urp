defmodule URP.ConnectionTest do
  use ExUnit.Case, async: false

  alias URP.{Bridge, Connection, Pool}
  alias URP.Protocol, as: P

  # A soffice that speaks just enough URP to connect to and ask for its
  # filters, and follows `script` on each call: `nil` (reply immediately),
  # `:hang_up`, `:say_nothing`, or `:gate` (pause until the test sends
  # `:reply` or `:hang_up`).
  defmodule FakeSoffice do
    @interface "com.sun.star.uno.XInterface"

    def start(script, opts \\ []) do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      oid = Keyword.get_lazy(opts, :oid, fn -> "fake-#{System.unique_integer([:positive])}" end)
      notify = Keyword.get(opts, :notify)

      ExUnit.Callbacks.start_supervised!(%{
        id: {__MODULE__, port},
        start: {Task, :start_link, [fn -> run(listen, script, oid, notify) end]},
        restart: :temporary
      })

      port
    end

    defp run(listen, script, oid, notify) do
      {:ok, script} = Agent.start_link(fn -> script end)
      accept(listen, script, oid, notify)
    end

    defp accept(listen, script, oid, notify) do
      {:ok, sock} = :gen_tcp.accept(listen)
      if notify, do: send(notify, {:accepted, oid, sock})

      spawn_link(fn ->
        try do
          handshake(sock)
          serve(sock, script, oid, notify)
        rescue
          URP.Error -> :ok
        end
      end)

      accept(listen, script, oid, notify)
    end

    defp handshake(sock) do
      header =
        P.header(4, "com.sun.star.bridge.XProtocolProperties", "UrpProtocolProperties", "tid")

      P.send_frame(sock, [header, <<1::32>>])
      recv_frame(sock, 1_000)
      P.send_frame(sock, <<0x80, 0::32>>)
      recv_frame(sock, 1_000)
      P.send_frame(sock, <<5>>)
      recv_frame(sock, 1_000)
    end

    defp recv_frame(sock, timeout \\ 5_000) do
      {1, payload} = P.recv_block(sock, timeout)
      payload
    end

    # Our requests carry the function in their second byte. queryInterface (0)
    # is answered with an object in an any, release (2) is one-way, object
    # creation calls (3, 4) return an object, and filters (6) follow `script`.
    defp serve(sock, script, oid, notify) do
      case recv_frame(sock) do
        <<_flags, 0, _::binary>> ->
          reply(sock, P.encode(:any, {{:interface, @interface}, oid}))

        <<_flags, 2, _::binary>> ->
          :ok

        <<_flags, function, _::binary>> when function in [3, 4] ->
          reply(sock, P.encode({:interface, @interface}, oid))

        <<_flags, 6, _::binary>> ->
          filters = P.encode({:sequence, :string}, ["a", "b"])

          case Agent.get_and_update(script, &List.pop_at(&1, 0)) do
            nil ->
              reply(sock, filters)

            :hang_up ->
              :gen_tcp.close(sock)

            :say_nothing ->
              receive do: (:never -> :ok)

            :gate ->
              send(notify, {:gated, oid, self()})

              receive do
                :reply -> reply(sock, filters)
                :hang_up -> :gen_tcp.close(sock)
              end
          end
      end

      serve(sock, script, oid, notify)
    end

    defp reply(sock, body), do: P.send_frame(sock, [<<0x80>>, body])
  end

  defp start_pool(script, opts \\ []) do
    name = :"connection_test_#{System.unique_integer([:positive])}"
    {port, opts} = Keyword.pop_lazy(opts, :port, fn -> FakeSoffice.start(script) end)

    start_supervised!(
      Supervisor.child_spec(
        {Pool, [name: name, host: "127.0.0.1", port: port, backoff_initial: 10] ++ opts},
        id: name
      )
    )

    name
  end

  defp filters(pool, opts \\ []), do: Pool.run(pool, :filters, opts, &Bridge.filters/1)

  defp wait_until(pred, deadline \\ System.monotonic_time(:millisecond) + 2_000) do
    cond do
      pred.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("timed out waiting for condition")

      true ->
        :erlang.yield()
        wait_until(pred, deadline)
    end
  end

  defp wait_idle(pool), do: wait_until(fn -> :sys.get_state(pool).ready != [] end)

  defp wait_shutdown_queued(conn) do
    wait_until(fn ->
      case Process.info(conn, :messages) do
        {:messages, msgs} -> Enum.any?(msgs, &match?({:EXIT, _, :shutdown}, &1))
        nil -> true
      end
    end)
  end

  def drained(_event, _measurements, meta, test), do: send(test, {:drain, meta.result})

  describe "a connection" do
    test "runs a job" do
      assert filters(start_pool([])) == {:ok, ["a", "b"]}
    end

    test "reconnects after soffice hangs up on a job, which fails" do
      pool = start_pool([:hang_up])

      assert {:error, %URP.Error{reason: :closed}} = filters(pool)
      assert filters(pool) == {:ok, ["a", "b"]}
    end

    test "reconnects in the background when soffice hangs up while idle" do
      port = FakeSoffice.start([], oid: "idle-drop", notify: self())
      pool = start_pool([], port: port)

      assert_receive {:accepted, "idle-drop", sock}, 1_000
      assert filters(pool) == {:ok, ["a", "b"]}
      wait_idle(pool)

      :gen_tcp.close(sock)
      assert_receive {:accepted, "idle-drop", _sock2}, 1_000
      assert filters(pool) == {:ok, ["a", "b"]}
    end

    test "reconnects in the background when unexpected bytes arrive while idle" do
      port = FakeSoffice.start([], oid: "idle-rel", notify: self())
      pool = start_pool([], port: port)

      assert_receive {:accepted, "idle-rel", sock}, 1_000
      assert filters(pool) == {:ok, ["a", "b"]}
      wait_idle(pool)

      P.send_frame(sock, P.header(2, "com.sun.star.uno.XInterface", "idle-rel", "tid"))
      assert_receive {:accepted, "idle-rel", _sock2}, 1_000
      assert filters(pool) == {:ok, ["a", "b"]}
    end

    test "honors drain_timeout even when caller timeout is :infinity" do
      pool = start_pool([nil, :say_nothing], drain_timeout: 150)

      assert filters(pool) == {:ok, ["a", "b"]}
      assert {:error, %URP.Error{reason: :timeout}} = filters(pool, timeout: :infinity)
      assert filters(pool) == {:ok, ["a", "b"]}
    end

    test "gives up on a soffice that says nothing for drain_timeout, and reconnects" do
      :telemetry.attach(
        "connection-test",
        [:urp, :connection, :drain],
        &__MODULE__.drained/4,
        self()
      )

      on_exit(fn -> :telemetry.detach("connection-test") end)
      pool = start_pool([nil, :say_nothing], drain_timeout: 200)

      assert filters(pool) == {:ok, ["a", "b"]}
      assert {:error, %URP.Error{reason: :timeout}} = filters(pool, timeout: 50)
      assert_receive {:drain, {:error, %URP.Error{reason: :timeout}}}, 1_000
      assert filters(pool) == {:ok, ["a", "b"]}
    end

    test "finishes the job in hand when its pool is stopped" do
      port = FakeSoffice.start([:gate], oid: "shutdown-ok", notify: self())
      pool = start_pool([], port: port)

      job = Task.async(fn -> filters(pool) end)
      assert_receive {:gated, "shutdown-ok", handler}, 1_000
      [conn] = Map.keys(:sys.get_state(pool).held)

      spawn_link(fn ->
        wait_shutdown_queued(conn)
        send(handler, :reply)
      end)

      stop_supervised!(pool)
      assert Task.await(job) == {:ok, ["a", "b"]}
    end

    test "does not reconnect after a drop when its pool is shutting down" do
      port = FakeSoffice.start([:gate], oid: "shutdown-drop", notify: self())
      pool = start_pool([], port: port)

      assert_receive {:accepted, "shutdown-drop", _sock}, 1_000
      job = Task.async(fn -> filters(pool) end)
      assert_receive {:gated, "shutdown-drop", handler}, 1_000
      [conn] = Map.keys(:sys.get_state(pool).held)

      spawn_link(fn ->
        wait_shutdown_queued(conn)
        send(handler, :hang_up)
      end)

      stop_supervised!(pool)
      assert {:error, %URP.Error{reason: :closed}} = Task.await(job)
      refute_receive {:accepted, "shutdown-drop", _}, 100
    end

    test "serializes jobs per soffice across connections and pools, while running distinct ones in parallel" do
      port1 = FakeSoffice.start(List.duplicate(:gate, 4), oid: "s1", notify: self())
      port2 = FakeSoffice.start(List.duplicate(:gate, 2), oid: "s2", notify: self())

      pool_a = start_pool([], port: port1, pool_size: 3)
      pool_b = start_pool([], port: port1, pool_size: 2)
      pool_c = start_pool([], port: port2, pool_size: 1)

      tasks =
        for pool <- [pool_a, pool_a, pool_b, pool_b, pool_c, pool_c],
            do: Task.async(fn -> filters(pool) end)

      # Both distinct soffices enter a call simultaneously while neither runs >1 at a time.
      assert_receive {:gated, "s1", h1}, 1_000
      assert_receive {:gated, "s2", h2}, 1_000
      refute_receive {:gated, _, _}, 50

      send(h2, :reply)
      assert_receive {:gated, "s2", h2_next}, 1_000
      send(h2_next, :reply)

      Enum.reduce(1..3, h1, fn _, prev ->
        send(prev, :reply)
        assert_receive {:gated, "s1", next}, 1_000
        refute_receive {:gated, "s1", _}, 10
        next
      end)
      |> send(:reply)

      assert Enum.all?(Task.await_many(tasks, 5_000), &(&1 == {:ok, ["a", "b"]}))
    end
  end

  describe "address/2" do
    setup do
      lookup = :inet_db.res_option(:lookup)
      :inet_db.set_lookup([:file | lookup])
      name = "soffice-#{System.unique_integer([:positive])}"
      v6_name = "soffice-v6-#{System.unique_integer([:positive])}"
      :inet_db.add_host({127, 0, 0, 102}, [String.to_charlist(name)])
      :inet_db.add_host({127, 0, 0, 101}, [String.to_charlist(name)])
      :inet_db.add_host({0xFD00, 0, 0, 0, 0, 0, 0, 2}, [String.to_charlist(v6_name)])
      :inet_db.add_host({0xFD00, 0, 0, 0, 0, 0, 0, 1}, [String.to_charlist(v6_name)])

      on_exit(fn ->
        :inet_db.del_host({127, 0, 0, 101})
        :inet_db.del_host({127, 0, 0, 102})
        :inet_db.del_host({0xFD00, 0, 0, 0, 0, 0, 0, 1})
        :inet_db.del_host({0xFD00, 0, 0, 0, 0, 0, 0, 2})
        :inet_db.set_lookup(lookup)
      end)

      %{name: name, v6_name: v6_name}
    end

    test "gives each connection of a pool the next IPv4 address in turn", %{name: name} do
      assert Connection.address(name, 0) == {127, 0, 0, 101}
      assert Connection.address(name, 1) == {127, 0, 0, 102}
      assert Connection.address(name, 2) == {127, 0, 0, 101}
    end

    test "resolves IPv6-only hosts in turn", %{v6_name: v6_name} do
      assert Connection.address(v6_name, 0) == {0xFD00, 0, 0, 0, 0, 0, 0, 1}
      assert Connection.address(v6_name, 1) == {0xFD00, 0, 0, 0, 0, 0, 0, 2}
    end

    test "parses IPv4 and IPv6 literals directly" do
      assert Connection.address("127.0.0.1", 3) == {127, 0, 0, 1}
      assert Connection.address("::1", 3) == {0, 0, 0, 0, 0, 0, 0, 1}
    end

    test "falls back to the name itself when resolution fails" do
      assert Connection.address("urp-pool.invalid", 0) == "urp-pool.invalid"
    end
  end
end
