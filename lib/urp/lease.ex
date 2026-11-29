defmodule URP.Lease do
  @moduledoc false

  # Cluster-wide one-at-a-time lease per `soffice` process, built on OTP's
  # `:global` and `:pg`.
  #
  # Each `soffice` is identified by the UNO OID of its
  # `StarOffice.ComponentContext`. Holding a lease registers `{URP.Lease, sid}`
  # under the connection's pid so OTP releases it if the connection or node
  # goes down. Queues waiting on a busy `soffice` join its `:pg` group.

  @type soffice_id :: String.t() | reference()

  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: %{id: __MODULE__, start: {:pg, :start_link, [__MODULE__]}}

  @spec watch(soffice_id()) :: :ok
  def watch(sid), do: :pg.join(__MODULE__, sid, self())

  @spec unwatch(soffice_id()) :: :ok | :not_joined
  def unwatch(sid), do: :pg.leave(__MODULE__, sid, self())

  @spec acquire(soffice_id(), pid()) :: :ok | {:busy, pid() | nil}
  def acquire(sid, conn) do
    ensure_synced()
    do_acquire({__MODULE__, sid}, conn, 3)
  end

  defp do_acquire(_name, _conn, 0), do: {:busy, nil}

  defp do_acquire(name, conn, attempts) do
    case :global.register_name(name, conn, &__MODULE__.keep/3) do
      :yes ->
        :ok

      :no ->
        case :global.whereis_name(name) do
          pid when is_pid(pid) -> {:busy, pid}
          :undefined -> do_acquire(name, conn, attempts - 1)
        end
    end
  end

  @spec release(soffice_id(), pid()) :: :remote | :local | :none
  def release(sid, conn) do
    name = {__MODULE__, sid}

    if :global.whereis_name(name) == conn do
      :global.unregister_name(name)
      all_local = :pg.get_local_members(__MODULE__, sid)
      remote = :pg.get_members(__MODULE__, sid) -- all_local
      other_local = all_local -- [self()]

      for q <- remote ++ other_local, do: send(q, {:lease_released, sid})

      cond do
        remote != [] -> :remote
        other_local != [] -> :local
        true -> :none
      end
    else
      :none
    end
  end

  # On a partition heal where two nodes leased the same soffice, keep one
  # deterministically without killing either connection process.
  @spec keep(term(), pid(), pid()) :: pid()
  def keep(_name, pid1, pid2), do: if(node(pid1) <= node(pid2), do: pid1, else: pid2)

  # Only sync `:global` when cluster membership changes, avoiding a full-mesh
  # sync on every acquire in steady state.
  defp ensure_synced do
    nodes = Enum.sort(Node.list())

    if :persistent_term.get(__MODULE__, []) != nodes do
      if nodes != [], do: :global.sync()
      :persistent_term.put(__MODULE__, nodes)
    end
  end
end
