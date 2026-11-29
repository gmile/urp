defmodule URP.LeaseTest do
  use ExUnit.Case, async: false

  alias URP.ConnectionTest.FakeSoffice
  alias URP.Lease

  test "leases a soffice to one connection at a time and releases on owner exit" do
    sid = "soffice-#{System.unique_integer([:positive])}"
    other_sid = "soffice-other-#{System.unique_integer([:positive])}"
    test = self()

    spawn_link(fn ->
      Lease.watch(sid)
      send(test, :watching)

      receive do
        msg -> send(test, {:watched, msg})
      end
    end)

    assert_receive :watching

    c1 = spawn(fn -> receive do: (:never -> :ok) end)
    c2 = spawn_link(fn -> receive do: (:never -> :ok) end)

    assert :ok = Lease.acquire(sid, c1)
    assert {:busy, ^c1} = Lease.acquire(sid, c2)

    # Non-holder release is ignored; releasing an unrelated sid does not wake watcher.
    assert :none = Lease.release(sid, c2)
    assert :ok = Lease.acquire(other_sid, c2)
    assert :none = Lease.release(other_sid, c2)
    refute_receive {:watched, _}, 20
    assert {:busy, ^c1} = Lease.acquire(sid, c2)

    # Holder release wakes only queues watching that sid.
    assert :local = Lease.release(sid, c1)
    assert_receive {:watched, {:lease_released, ^sid}}

    # Crashing holder releases automatically.
    assert :ok = Lease.acquire(sid, c1)
    Process.exit(c1, :kill)
    assert eventually(fn -> Lease.acquire(sid, c2) == :ok end)
    assert :none = Lease.release(sid, c2)
  end

  describe "cluster" do
    setup do
      unless Node.alive?() do
        System.cmd("epmd", ["-daemon"])
        :net_kernel.start([:"urp_test_#{System.unique_integer([:positive])}", :shortnames])
      end

      :ok
    end

    defp start_peer(label, opts \\ []) do
      args =
        Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++
          [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]

      peer = %{name: :"urp_#{label}_#{System.unique_integer([:positive])}", args: args}
      peer = if opts[:isolated], do: Map.put(peer, :connection, :standard_io), else: peer
      {:ok, pid, name} = :peer.start(peer)

      {:ok, _} =
        if opts[:isolated],
          do: :peer.call(pid, Application, :ensure_all_started, [:urp]),
          else: :erpc.call(name, Application, :ensure_all_started, [:urp])

      on_exit(fn -> try do: :peer.stop(pid), catch: (:exit, _ -> :ok) end)
      {pid, name}
    end

    test "serializes a shared soffice across nodes while running distinct ones in parallel" do
      p1 = FakeSoffice.start(List.duplicate(:gate, 3), oid: "c1", notify: self())
      p2 = FakeSoffice.start(List.duplicate(:gate, 2), oid: "c2", notify: self())
      {_p1, n1} = start_peer(:a)
      {_p2, n2} = start_peer(:b)
      assert :erpc.call(n1, Node, :connect, [n2]) == true

      for n <- [n1, n2] do
        {:ok, _} =
          :erpc.call(n, Supervisor, :start_child, [
            URP.Supervisor,
            {URP, name: :p1, host: "127.0.0.1", port: p1, pool_size: 2, backoff_initial: 10}
          ])

        {:ok, _} =
          :erpc.call(n, Supervisor, :start_child, [
            URP.Supervisor,
            {URP, name: :p2, host: "127.0.0.1", port: p2, pool_size: 1, backoff_initial: 10}
          ])
      end

      tasks =
        for {n, pool} <- [{n1, :p1}, {n2, :p1}, {n1, :p1}, {n2, :p2}, {n1, :p2}],
            do: Task.async(fn -> :erpc.call(n, URP, :filters, [[pool: pool]]) end)

      # Both soffices run in parallel while neither accepts a concurrent second call.
      assert_receive {:gated, "c1", h1}, 5_000
      assert_receive {:gated, "c2", h2}, 5_000
      refute_receive {:gated, _, _}, 50

      send(h2, :reply)
      assert_receive {:gated, "c2", h2_next}, 5_000
      send(h2_next, :reply)

      Enum.reduce(1..2, h1, fn _, prev ->
        send(prev, :reply)
        assert_receive {:gated, "c1", next}, 5_000
        refute_receive {:gated, "c1", _}, 10
        next
      end)
      |> send(:reply)

      assert Enum.all?(Task.await_many(tasks, 10_000), &(&1 == {:ok, ["a", "b"]}))
    end

    test "releases on node down and syncs in-flight leases when a new node joins" do
      {p1, n1} = start_peer(:join_a, isolated: true)
      {p2, _n2} = start_peer(:join_b, isolated: true)
      sid = "soffice-cluster-#{System.unique_integer([:positive])}"

      c1 = :peer.call(p1, :erlang, :spawn, [Process, :sleep, [:infinity]])
      c2 = :peer.call(p2, :erlang, :spawn, [Process, :sleep, [:infinity]])

      # n1 leases before n2 joins (e.g. via DNSCluster); n2 sees it immediately after connect.
      assert :ok = :peer.call(p1, Lease, :acquire, [sid, c1])
      assert :peer.call(p2, Node, :connect, [n1]) == true
      assert {:busy, ^c1} = :peer.call(p2, Lease, :acquire, [sid, c2])

      # Stopping n1 releases the lease so n2 can acquire it.
      :peer.stop(p1)
      assert eventually(fn -> :peer.call(p2, Lease, :acquire, [sid, c2]) == :ok end)
      assert :none = :peer.call(p2, Lease, :release, [sid, c2])
    end

    test "does not starve a remote node under sustained local contention" do
      port =
        FakeSoffice.start([nil, nil | List.duplicate(:gate, 5)], oid: "fair-sid", notify: self())

      {_p1, n1} = start_peer(:fair_a)
      {_p2, n2} = start_peer(:fair_b)
      assert :erpc.call(n1, Node, :connect, [n2]) == true

      for n <- [n1, n2] do
        {:ok, _} =
          :erpc.call(n, Supervisor, :start_child, [
            URP.Supervisor,
            {URP, name: :fair, host: "127.0.0.1", port: port, pool_size: 1, backoff_initial: 10}
          ])
      end

      # Warm up both nodes so connections are ready on the same soffice.
      assert {:ok, _} = :erpc.call(n1, URP, :filters, [[pool: :fair]])
      assert {:ok, _} = :erpc.call(n2, URP, :filters, [[pool: :fair]])

      test = self()

      n1_tasks =
        for i <- 1..4 do
          Task.async(fn ->
            res = :erpc.call(n1, URP, :filters, [[pool: :fair]])
            send(test, {:done, :n1, i})
            res
          end)
        end

      # Wait until n1 holds the lease with 3 jobs queued behind it, then queue n2
      # and wait until n2 is watching the sid in :pg before releasing n1's first job.
      assert_receive {:gated, "fair-sid", h1}, 5_000

      assert eventually(fn ->
               match?({:ok, %{queued: 3}}, :erpc.call(n1, URP, :status, [[pool: :fair]]))
             end)

      n2_task =
        Task.async(fn ->
          res = :erpc.call(n2, URP, :filters, [[pool: :fair]])
          send(test, {:done, :n2, 1})
          res
        end)

      assert eventually(fn ->
               is_map_key(:erpc.call(n2, :sys, :get_state, [:fair]).waiting_sids, "fair-sid")
             end)

      Enum.reduce(1..4, h1, fn _, prev ->
        send(prev, :reply)
        assert_receive {:gated, "fair-sid", next}, 5_000
        next
      end)
      |> send(:reply)

      assert Enum.all?(Task.await_many([n2_task | n1_tasks], 10_000), &(&1 == {:ok, ["a", "b"]}))

      order =
        for _ <- 1..5 do
          receive do
            {:done, who, _} -> who
          end
        end

      assert Enum.find_index(order, &(&1 == :n2)) < 4
    end
  end

  defp eventually(fun, deadline \\ System.monotonic_time(:millisecond) + 2_000) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(10) && eventually(fun, deadline)
    end
  end
end
