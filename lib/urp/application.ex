defmodule URP.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([URP.Lease], strategy: :one_for_one, name: URP.Supervisor)
  end
end
