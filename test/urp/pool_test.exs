defmodule URP.PoolTest do
  use ExUnit.Case, async: true

  alias URP.Pool

  setup do
    %{pool: start_queue()}
  end

  defp start_queue(opts \\ []) do
    name = :"pool_queue_test_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: name, start: {GenServer, :start_link, [Pool, opts, [name: name]]}})
    name
  end

  defp job(deadline \\ :infinity), do: %{fun: &Function.identity/1, deadline: deadline, opts: []}

  defp enqueue(pool, job, caller \\ self()) do
    ref = make_ref()
    send(pool, {:"$gen_call", {caller, ref}, {:run, job}})
    ref
  end

  test "validates pool options on start" do
    assert_raise NimbleOptions.ValidationError, fn -> URP.start_link(pool_size: 0) end
    assert_raise NimbleOptions.ValidationError, fn -> URP.start_link(pool_size: :bad) end
    assert_raise NimbleOptions.ValidationError, fn -> URP.start_link(dns_refresh_interval: 0) end
    assert_raise NimbleOptions.ValidationError, fn -> URP.start_link(max_queue_size: -1) end
    assert_raise NimbleOptions.ValidationError, fn -> URP.start_link(unknown: true) end
    assert_raise NimbleOptions.ValidationError, fn -> URP.start_link(port: "2002") end

    assert {:ok, validated} =
             NimbleOptions.validate(
               [pool_size: :auto, dns_refresh_interval: :infinity],
               Pool.options_schema()
             )

    assert validated[:pool_size] == :auto
    assert validated[:dns_refresh_interval] == :infinity
  end

  test "a job goes to a connection that is ready, which answers its caller", %{pool: pool} do
    Pool.ready(pool)
    ref = enqueue(pool, job())

    assert_receive {:job, from, %{deadline: :infinity}}
    GenServer.reply(from, :done)
    assert_receive {^ref, :done}
  end

  test "a job waits until a connection is ready", %{pool: pool} do
    enqueue(pool, job())
    :sys.get_state(pool)
    refute_receive {:job, _from, _job}, 0

    Pool.ready(pool)
    assert_receive {:job, _from, _job}
  end

  test "jobs are handed out in the order they came", %{pool: pool} do
    for n <- 1..3, do: enqueue(pool, Map.put(job(), :n, n))

    for n <- 1..3 do
      Pool.ready(pool)
      assert_receive {:job, _from, %{n: ^n}}
    end
  end

  test "a connection gets one job each time it says it is ready", %{pool: pool} do
    Pool.ready(pool)
    enqueue(pool, job())
    enqueue(pool, job())
    :sys.get_state(pool)

    assert_receive {:job, _from, _job}
    refute_receive {:job, _from, _job}, 0
  end

  test "a job whose caller has stopped waiting is never handed out", %{pool: pool} do
    enqueue(pool, Map.put(job(Pool.deadline(-1)), :n, :expired))
    enqueue(pool, Map.put(job(), :n, :live))

    Pool.ready(pool)
    assert_receive {:job, _from, %{n: :live}}
  end

  test "a connection that has gone is not handed a job", %{pool: pool} do
    test = self()

    {gone, ref} =
      spawn_monitor(fn ->
        Pool.ready(pool)
        :sys.get_state(pool)
        send(test, :registered)
      end)

    assert_receive :registered
    assert_receive {:DOWN, ^ref, :process, ^gone, :normal}
    :sys.get_state(pool)

    Pool.ready(pool)
    enqueue(pool, job())
    assert_receive {:job, _from, _job}
  end

  test "two connections to the same soffice do not run concurrently", %{pool: pool} do
    test = self()
    shared = "soffice-#{System.unique_integer([:positive])}"

    conn = fn tag ->
      spawn_link(fn ->
        Pool.ready(pool, shared)

        receive do
          {:job, from, job} ->
            send(test, {:started, tag, job.n})
            receive do: (:go -> :ok)
            GenServer.reply(from, tag)
            Pool.ready(pool, shared)
        end
      end)
    end

    a = conn.(:a)
    b = conn.(:b)
    :sys.get_state(pool)

    r1 = enqueue(pool, Map.put(job(), :n, 1))
    r2 = enqueue(pool, Map.put(job(), :n, 2))
    :sys.get_state(pool)

    assert_receive {:started, :a, 1}
    refute_receive {:started, :b, _}, 0

    send(a, :go)
    assert_receive {:started, :b, 2}
    send(b, :go)
    assert_receive {^r1, :a}
    assert_receive {^r2, :b}
  end

  test "replies with :closed immediately when a connection crashes mid-job", %{pool: pool} do
    test = self()

    conn =
      spawn(fn ->
        Pool.ready(pool)

        receive do
          {:job, _from, _job} ->
            send(test, :got_job)
            receive do: (:never -> :ok)
        end
      end)

    ref = enqueue(pool, job())
    assert_receive :got_job

    Process.exit(conn, :kill)
    assert_receive {^ref, {{:error, %URP.Error{reason: :closed}}, _started}}, 500
  end

  test "skips jobs whose caller died while queued", %{pool: pool} do
    {dead, mon} = spawn_monitor(fn -> receive do: (:never -> :ok) end)
    enqueue(pool, Map.put(job(), :n, :dead), dead)
    :sys.get_state(pool)

    Process.exit(dead, :kill)
    assert_receive {:DOWN, ^mon, :process, ^dead, :killed}

    enqueue(pool, Map.put(job(), :n, :live))
    Pool.ready(pool)
    assert_receive {:job, _from, %{n: :live}}
  end

  test "prunes expired jobs queued behind a live head job", %{pool: pool} do
    enqueue(pool, Map.put(job(), :n, :live))
    enqueue(pool, Map.put(job(Pool.deadline(-1)), :n, :expired_tail))
    enqueue(pool, Map.put(job(), :n, :live_tail))

    %{jobs: jobs} = :sys.get_state(pool)
    assert Enum.map(:queue.to_list(jobs), fn {_from, j} -> j.n end) == [:live, :live_tail]
  end

  test "rejects callers with :overloaded once max_queue_size is reached" do
    name = start_queue(max_queue_size: 1)

    {dead, mon} = spawn_monitor(fn -> receive do: (:never -> :ok) end)
    enqueue(name, Map.put(job(), :n, :first), dead)
    :sys.get_state(name)

    assert {:error, %URP.Error{reason: :overloaded}} =
             Pool.run(name, :version, [], &Function.identity/1)

    # Once the queued caller dies, the slot opens up again.
    Process.exit(dead, :kill)
    assert_receive {:DOWN, ^mon, :process, ^dead, :killed}

    enqueue(name, Map.put(job(), :n, :second))
    Pool.ready(name)
    assert_receive {:job, _from, %{n: :second}}
  end

  test "max_queue_size: 0 dispatches immediately when a connection is ready and rejects otherwise" do
    name = start_queue(max_queue_size: 0)

    assert {:error, %URP.Error{reason: :overloaded}} =
             Pool.run(name, :version, [], &Function.identity/1)

    Pool.ready(name)
    ref = enqueue(name, job())
    assert_receive {:job, from, _job}
    GenServer.reply(from, :done)
    assert_receive {^ref, :done}
  end

  test "status/1 reports ready, busy, and live queued counts", %{pool: pool} do
    assert {:ok, %{connections: 0, connected: 0, ready: 0, busy: 0, queued: 0}} =
             URP.status(pool: pool)

    Pool.ready(pool)

    assert {:ok, %{connections: 1, connected: 1, ready: 1, busy: 0, queued: 0}} =
             URP.status(pool: pool)

    ref = enqueue(pool, job())
    assert_receive {:job, from, _job}
    enqueue(pool, job())
    enqueue(pool, job(Pool.deadline(-1)))

    assert {:ok, %{connections: 1, connected: 1, ready: 0, busy: 1, queued: 1}} =
             URP.status(pool: pool)

    GenServer.reply(from, :done)
    assert_receive {^ref, :done}
  end

  describe "resolve/1 and desired_targets/3" do
    test "parses IPv4 and IPv6 literals directly and returns :error for unknown hosts" do
      assert Pool.resolve("127.0.0.1") == {:ok, [{127, 0, 0, 1}]}
      assert Pool.resolve("::1") == {:ok, [{0, 0, 0, 0, 0, 0, 0, 1}]}
      assert Pool.resolve("urp-pool.invalid") == :error
    end

    test ":auto assigns one connection per resolved address" do
      a = {10, 0, 0, 1}
      b = {10, 0, 0, 2}
      c = {10, 0, 0, 3}

      assert Pool.desired_targets([a], :auto, %{}) == %{a => 1}
      assert Pool.desired_targets([a, b, c], :auto, %{a => 1}) == %{a => 1, b => 1, c => 1}
    end

    test "integer pool_size spreads evenly and replaces removed IPs without collision" do
      a = {10, 0, 0, 1}
      b = {10, 0, 0, 2}
      c = {10, 0, 0, 3}

      # Initial spread of 3 connections across 2 addresses.
      assert Pool.desired_targets([b, c], 3, %{}) == %{b => 2, c => 1}

      # Replacing c with a (which sorts before b) keeps b at 1 and assigns a => 1.
      assert Pool.desired_targets([a, b], 2, %{b => 1, c => 1}) == %{a => 1, b => 1}

      # Preserves currently held addresses when pool_size < length(addrs) to avoid churn.
      assert Pool.desired_targets([a, b, c], 2, %{b => 1, c => 1}) == %{b => 1, c => 1}
    end
  end
end
