defmodule URP.QueueTest do
  use ExUnit.Case, async: true

  alias URP.Queue

  setup do
    name = :"queue_test_#{System.unique_integer([:positive])}"
    start_supervised!({Queue, name})
    %{queue: name}
  end

  defp job(deadline \\ :infinity), do: %{fun: &Function.identity/1, deadline: deadline, opts: []}

  defp enqueue(queue, job, caller \\ self()) do
    ref = make_ref()
    send(queue, {:"$gen_call", {caller, ref}, {:run, job}})
    ref
  end

  test "a job goes to a connection that is ready, which answers its caller", %{queue: queue} do
    Queue.ready(queue)
    ref = enqueue(queue, job())

    assert_receive {:job, from, %{deadline: :infinity}}
    GenServer.reply(from, :done)
    assert_receive {^ref, :done}
  end

  test "a job waits until a connection is ready", %{queue: queue} do
    enqueue(queue, job())
    :sys.get_state(queue)
    refute_receive {:job, _from, _job}, 0

    Queue.ready(queue)
    assert_receive {:job, _from, _job}
  end

  test "jobs are handed out in the order they came", %{queue: queue} do
    for n <- 1..3, do: enqueue(queue, Map.put(job(), :n, n))

    for n <- 1..3 do
      Queue.ready(queue)
      assert_receive {:job, _from, %{n: ^n}}
    end
  end

  test "a connection gets one job each time it says it is ready", %{queue: queue} do
    Queue.ready(queue)
    enqueue(queue, job())
    enqueue(queue, job())
    :sys.get_state(queue)

    assert_receive {:job, _from, _job}
    refute_receive {:job, _from, _job}, 0
  end

  test "a job whose caller has stopped waiting is never handed out", %{queue: queue} do
    enqueue(queue, Map.put(job(Queue.deadline(-1)), :n, :expired))
    enqueue(queue, Map.put(job(), :n, :live))

    Queue.ready(queue)
    assert_receive {:job, _from, %{n: :live}}
  end

  test "a connection that has gone is not handed a job", %{queue: queue} do
    test = self()

    {gone, ref} =
      spawn_monitor(fn ->
        Queue.ready(queue)
        :sys.get_state(queue)
        send(test, :registered)
      end)

    assert_receive :registered
    assert_receive {:DOWN, ^ref, :process, ^gone, :normal}
    :sys.get_state(queue)

    Queue.ready(queue)
    enqueue(queue, job())
    assert_receive {:job, _from, _job}
  end

  test "two connections to the same soffice do not run concurrently", %{queue: queue} do
    test = self()
    shared = "soffice-#{System.unique_integer([:positive])}"

    conn = fn tag ->
      spawn_link(fn ->
        Queue.ready(queue, shared)

        receive do
          {:job, from, job} ->
            send(test, {:started, tag, job.n})
            receive do: (:go -> :ok)
            GenServer.reply(from, tag)
            Queue.ready(queue, shared)
        end
      end)
    end

    a = conn.(:a)
    b = conn.(:b)
    :sys.get_state(queue)

    r1 = enqueue(queue, Map.put(job(), :n, 1))
    r2 = enqueue(queue, Map.put(job(), :n, 2))
    :sys.get_state(queue)

    assert_receive {:started, :a, 1}
    refute_receive {:started, :b, _}, 0

    send(a, :go)
    assert_receive {:started, :b, 2}
    send(b, :go)
    assert_receive {^r1, :a}
    assert_receive {^r2, :b}
  end

  test "replies with :closed immediately when a connection crashes mid-job", %{queue: queue} do
    test = self()

    conn =
      spawn(fn ->
        Queue.ready(queue)

        receive do
          {:job, _from, _job} ->
            send(test, :got_job)
            receive do: (:never -> :ok)
        end
      end)

    ref = enqueue(queue, job())
    assert_receive :got_job

    Process.exit(conn, :kill)
    assert_receive {^ref, {{:error, %URP.Error{reason: :closed}}, _started}}, 500
  end

  test "skips jobs whose caller died while queued", %{queue: queue} do
    {dead, mon} = spawn_monitor(fn -> receive do: (:never -> :ok) end)
    enqueue(queue, Map.put(job(), :n, :dead), dead)
    :sys.get_state(queue)

    Process.exit(dead, :kill)
    assert_receive {:DOWN, ^mon, :process, ^dead, :killed}

    enqueue(queue, Map.put(job(), :n, :live))
    Queue.ready(queue)
    assert_receive {:job, _from, %{n: :live}}
  end

  test "prunes expired jobs queued behind a live head job", %{queue: queue} do
    enqueue(queue, Map.put(job(), :n, :live))
    enqueue(queue, Map.put(job(Queue.deadline(-1)), :n, :expired_tail))
    enqueue(queue, Map.put(job(), :n, :live_tail))

    %{jobs: jobs} = :sys.get_state(queue)
    assert Enum.map(:queue.to_list(jobs), fn {_from, j} -> j.n end) == [:live, :live_tail]
  end
end
