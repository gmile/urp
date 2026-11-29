defmodule URP.PoolReconnectTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag timeout: 30_000

  @handler_id "pool-reconnect-test-handler"

  def handle_event(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry_event, event, measurements, metadata})
  end

  setup do
    :telemetry.attach(
      @handler_id,
      [:urp, :connection, :retry],
      &__MODULE__.handle_event/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(@handler_id) end)
  end

  defp unused_port! do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  test "backoff grows exponentially and caps at backoff_max" do
    port = unused_port!()
    pool_name = :"backoff_cap_test_#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        pool =
          start_supervised!(
            Supervisor.child_spec(
              {URP.Pool,
               name: pool_name,
               host: "127.0.0.1",
               port: port,
               pool_size: 1,
               backoff_initial: 10,
               backoff_max: 30},
              id: pool_name
            )
          )

        for {attempt, delay} <- [{1, 10}, {2, 20}, {3, 30}, {4, 30}] do
          assert_receive {:telemetry_event, [:urp, :connection, :retry],
                          %{attempt: ^attempt, delay: ^delay}, %{port: ^port}},
                         5_000
        end

        assert Process.alive?(pool)
        stop_supervised!(pool_name)
      end)

    assert log =~ "URP connection failed (attempt 1, retry in 10ms)"
    assert log =~ "URP connection failed (attempt 2, retry in 20ms)"
    assert log =~ "URP connection failed (attempt 3, retry in 30ms)"
    assert log =~ "URP connection failed (attempt 4, retry in 30ms)"
  end

  test "a pool spreads its workers over every address the host resolves to" do
    lookup = :inet_db.res_option(:lookup)
    :inet_db.set_lookup([:file | lookup])
    name = "soffice-pair-#{System.unique_integer([:positive])}"
    :inet_db.add_host({127, 0, 0, 101}, [String.to_charlist(name)])
    :inet_db.add_host({127, 0, 0, 102}, [String.to_charlist(name)])

    on_exit(fn ->
      :inet_db.del_host({127, 0, 0, 101})
      :inet_db.del_host({127, 0, 0, 102})
      :inet_db.set_lookup(lookup)
    end)

    port = unused_port!()
    pool_name = :"spread_test_#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        start_supervised!(
          Supervisor.child_spec(
            {URP.Pool,
             name: pool_name,
             host: name,
             port: port,
             pool_size: 2,
             connect_timeout: 100,
             backoff_initial: 10,
             backoff_max: 100},
            id: pool_name
          )
        )

        assert_receive {:telemetry_event, [:urp, :connection, :retry], %{attempt: 1},
                        %{port: ^port, address: first}},
                       5_000

        assert_receive {:telemetry_event, [:urp, :connection, :retry], %{attempt: 1},
                        %{port: ^port, address: second}},
                       5_000

        assert Enum.sort([first, second]) == ["127.0.0.101", "127.0.0.102"]
        stop_supervised!(pool_name)
      end)

    assert log =~ "URP connection failed (attempt 1, retry in 10ms)"
  end

  test "a job nobody takes in time is an error, and the span still closes" do
    port = unused_port!()
    pool_name = :"timeout_test_#{System.unique_integer([:positive])}"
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
        start_supervised!(
          Supervisor.child_spec(
            {URP.Pool,
             name: pool_name,
             host: "127.0.0.1",
             port: port,
             pool_size: 1,
             backoff_initial: 10,
             backoff_max: 30},
            id: pool_name
          )
        )

        assert {:error, %URP.Error{reason: :timeout}} =
                 URP.Pool.run(pool_name, :version, [timeout: 20], &URP.Bridge.version/1)

        assert_receive {:telemetry_event, [:urp, :call, :start], %{system_time: system_time},
                        metadata}

        assert is_integer(system_time)
        assert metadata.operation == :version

        assert_receive {:telemetry_event, [:urp, :call, :stop], measurements, metadata}
        assert measurements.duration > 0
        refute Map.has_key?(measurements, :queue_time)
        refute Map.has_key?(measurements, :service_time)
        assert metadata.result == :error

        stop_supervised!(pool_name)
      end)

    assert log =~ "URP connection failed (attempt 1, retry in 10ms)"
  end
end
