defmodule URP.PoolReconnectTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias URP.ConnectionTest.FakeSoffice
  alias URP.Pool

  @moduletag timeout: 30_000

  @handler_id "pool-reconnect-test-handler"

  def handle_event(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry_event, event, measurements, metadata})
  end

  setup do
    lookup = :inet_db.res_option(:lookup)
    :inet_db.set_lookup([:file])

    :telemetry.attach(
      @handler_id,
      [:urp, :connection, :retry],
      &__MODULE__.handle_event/4,
      self()
    )

    on_exit(fn ->
      :telemetry.detach(@handler_id)
      :inet_db.set_lookup(lookup)
    end)
  end

  defp unused_port! do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp start_pool(opts) do
    name = :"pool_test_#{System.unique_integer([:positive])}"

    defaults = [
      name: name,
      host: "127.0.0.1",
      connect_timeout: 50,
      backoff_initial: 10,
      backoff_max: 50,
      dns_refresh_interval: :infinity
    ]

    pid = start_supervised!({URP, Keyword.merge(defaults, opts)})
    {name, pid}
  end

  defp with_hosts(ips, host, extra_cleanup \\ []) do
    charlist = String.to_charlist(host)
    for ip <- ips, do: :inet_db.add_host(ip, [charlist])
    on_exit(fn -> for ip <- ips ++ extra_cleanup, do: :inet_db.del_host(ip) end)
    charlist
  end

  defp endpoints(pool), do: :sys.get_state(pool).endpoints
  defp endpoint_ips(pool), do: pool |> endpoints() |> Map.values() |> Enum.sort()
  defp pid_for(pool, ip), do: Enum.find_value(endpoints(pool), fn {p, a} -> if a == ip, do: p end)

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

  test "backoff grows exponentially and caps at backoff_max" do
    port = unused_port!()

    log =
      capture_log(fn ->
        {name, sup} = start_pool(port: port, backoff_max: 30)

        for {attempt, delay} <- [{1, 10}, {2, 20}, {3, 30}, {4, 30}] do
          assert_receive {:telemetry_event, [:urp, :connection, :retry],
                          %{attempt: ^attempt, delay: ^delay}, %{port: ^port}},
                         5_000
        end

        assert Process.alive?(sup)
        stop_supervised!(name)
      end)

    for {attempt, delay} <- [{1, 10}, {2, 20}, {3, 30}, {4, 30}] do
      assert log =~ "URP connection failed (attempt #{attempt}, retry in #{delay}ms)"
    end
  end

  test "a pool spreads its workers over every address the host resolves to" do
    host = "soffice-pair-#{System.unique_integer([:positive])}"
    with_hosts([{127, 0, 0, 101}, {127, 0, 0, 102}], host)
    port = unused_port!()

    log =
      capture_log(fn ->
        {name, _} = start_pool(host: host, port: port, pool_size: 2, connect_timeout: 100)

        assert_receive {:telemetry_event, [:urp, :connection, :retry], %{attempt: 1},
                        %{port: ^port, address: first}},
                       5_000

        assert_receive {:telemetry_event, [:urp, :connection, :retry], %{attempt: 1},
                        %{port: ^port, address: second}},
                       5_000

        assert Enum.sort([first, second]) == ["127.0.0.101", "127.0.0.102"]
        stop_supervised!(name)
      end)

    assert log =~ "URP connection failed (attempt 1, retry in 10ms)"
  end

  test "a job nobody takes in time is an error, and the span still closes" do
    port = unused_port!()
    handler_id = "#{@handler_id}-call-span"

    :telemetry.attach_many(
      handler_id,
      [[:urp, :call, :start], [:urp, :call, :stop]],
      &__MODULE__.handle_event/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    log =
      capture_log(fn ->
        {name, _} = start_pool(port: port, backoff_max: 30)

        assert {:error, %URP.Error{reason: :timeout}} = URP.version(pool: name, timeout: 20)

        assert_receive {:telemetry_event, [:urp, :call, :start], %{system_time: system_time},
                        %{operation: :version}}

        assert is_integer(system_time)

        assert_receive {:telemetry_event, [:urp, :call, :stop], measurements, %{result: :error}}
        assert measurements.duration > 0
        refute Map.has_key?(measurements, :queue_time)
        refute Map.has_key?(measurements, :service_time)

        stop_supervised!(name)
      end)

    assert log =~ "URP connection failed (attempt 1, retry in 10ms)"
  end

  describe "DNS resolution and dynamic endpoint reconciliation" do
    test "resolves IPv4 and IPv6-only multi-address hostnames sorted and deduplicated" do
      v4 = "soffice-v4-#{System.unique_integer([:positive])}"
      v6 = "soffice-v6-#{System.unique_integer([:positive])}"
      with_hosts([{127, 0, 0, 102}, {127, 0, 0, 101}], v4)
      with_hosts([{0xFD00, 0, 0, 0, 0, 0, 0, 2}, {0xFD00, 0, 0, 0, 0, 0, 0, 1}], v6)

      assert Pool.resolve(v4) == {:ok, [{127, 0, 0, 101}, {127, 0, 0, 102}]}

      assert Pool.resolve(v6) ==
               {:ok, [{0xFD00, 0, 0, 0, 0, 0, 0, 1}, {0xFD00, 0, 0, 0, 0, 0, 0, 2}]}
    end

    test "pool_size: :auto scales connections up and down as DNS records change" do
      host = "soffice-auto-#{System.unique_integer([:positive])}"
      {ip1, ip2} = {{127, 0, 0, 101}, {127, 0, 0, 102}}
      charlist = with_hosts([ip1], host, [ip2])

      capture_log(fn ->
        {name, _} =
          start_pool(host: host, port: unused_port!(), pool_size: :auto, dns_refresh_interval: 20)

        wait_until(fn -> endpoint_ips(name) == [ip1] end)
        assert {:ok, %{connections: 1}} = URP.status(pool: name)

        # Scale up to 2 pods — periodic refresh picks up ip2 automatically.
        :inet_db.add_host(ip2, [charlist])
        wait_until(fn -> endpoint_ips(name) == [ip1, ip2] end)
        assert {:ok, %{connections: 2}} = URP.status(pool: name)

        # Scale back down to ip2 — ip1 worker is retired and stops.
        pid1 = pid_for(name, ip1)
        mon1 = Process.monitor(pid1)
        :inet_db.del_host(ip1)

        assert_receive {:DOWN, ^mon1, :process, ^pid1, :normal}, 2_000
        assert endpoint_ips(name) == [ip2]
        assert {:ok, %{connections: 1}} = URP.status(pool: name)
        stop_supervised!(name)
      end)
    end

    test "integer pool_size replaces a dead pod IP without double-pinning the surviving IP" do
      host = "soffice-replace-#{System.unique_integer([:positive])}"
      {ip1, ip2, ip3} = {{127, 0, 0, 101}, {127, 0, 0, 102}, {127, 0, 0, 103}}
      charlist = with_hosts([ip2, ip3], host, [ip1])

      capture_log(fn ->
        {name, _} = start_pool(host: host, port: unused_port!(), pool_size: 2)
        wait_until(fn -> endpoint_ips(name) == [ip2, ip3] end)

        surviving = pid_for(name, ip2)
        old = pid_for(name, ip3)
        mon = Process.monitor(old)

        # Replace .103 with .101 (sorts BEFORE .102): .102 stays untouched, .101 takes over.
        :inet_db.del_host(ip3)
        :inet_db.add_host(ip1, [charlist])
        send(name, :refresh_dns)

        assert_receive {:DOWN, ^mon, :process, ^old, :normal}, 2_000

        wait_until(fn ->
          endpoints(name)[surviving] == ip2 and endpoint_ips(name) == [ip1, ip2]
        end)

        stop_supervised!(name)
      end)
    end

    test "transient DNS failure keeps live connections, and unresolved boot migrates once DNS resolves" do
      host = "soffice-transient-#{System.unique_integer([:positive])}"
      ip1 = {127, 0, 0, 101}
      charlist = with_hosts([], host, [ip1])

      capture_log(fn ->
        {name, _} = start_pool(host: host, port: unused_port!(), pool_size: :auto)

        # Unresolved at boot: falls back to retrying the hostname itself.
        wait_until(fn -> endpoint_ips(name) == [host] end)

        # Once DNS resolves, migrates from fallback hostname to the resolved IP.
        :inet_db.add_host(ip1, [charlist])
        send(name, :refresh_dns)
        wait_until(fn -> endpoint_ips(name) == [ip1] end)
        live_pid = pid_for(name, ip1)

        # Subsequent transient DNS failure must NOT tear down the live endpoint.
        :inet_db.del_host(ip1)
        send(name, :refresh_dns)
        wait_until(fn -> not :sys.get_state(name).resolving end)

        assert endpoints(name) == %{live_pid => ip1}
        assert Process.alive?(live_pid)
        stop_supervised!(name)
      end)
    end

    test "retiring a busy connection lets its in-flight job finish cleanly before exiting" do
      host = "soffice-retire-#{System.unique_integer([:positive])}"
      {ip1, ip2} = {{127, 0, 0, 1}, {127, 0, 0, 102}}
      charlist = with_hosts([ip1], host, [ip2])
      port = FakeSoffice.start([:gate], oid: "retire-busy", notify: self())

      capture_log(fn ->
        {name, _} = start_pool(host: host, port: port, pool_size: :auto)

        job = Task.async(fn -> URP.filters(pool: name) end)
        assert_receive {:gated, "retire-busy", handler}, 2_000

        [busy_conn] = Map.keys(:sys.get_state(name).held)
        mon = Process.monitor(busy_conn)

        :inet_db.del_host(ip1)
        :inet_db.add_host(ip2, [charlist])
        send(name, :refresh_dns)

        wait_until(fn -> endpoint_ips(name) == [ip2] end)
        assert Process.alive?(busy_conn)

        send(handler, :reply)
        assert Task.await(job, 2_000) == {:ok, ["a", "b"]}
        assert_receive {:DOWN, ^mon, :process, ^busy_conn, :normal}, 2_000
        stop_supervised!(name)
      end)
    end
  end
end
