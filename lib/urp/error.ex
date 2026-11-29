defmodule URP.Error do
  @moduledoc """
  Error returned in `{:error, error}` and raised by `URP.convert!/2`.

  `reason` classifies what failed:

    * `:uno` — `soffice` refused the operation or raised a UNO exception
    * `:io` — reading a local input file or writing a local output file failed
    * `:timeout` — no answer arrived within `:timeout`
    * `:closed` — `soffice` closed the connection
    * `:unavailable` — the pool is not running
    * `:overloaded` — the pool queue reached `:max_queue_size`
    * `:protocol_error` — the exchange with `soffice` went wrong (details logged)
    * a POSIX atom (such as `:econnrefused`) — socket failure
  """

  defexception [:reason, :message]

  @type reason ::
          :uno
          | :io
          | :timeout
          | :closed
          | :unavailable
          | :overloaded
          | :protocol_error
          | :inet.posix()
  @type t :: %__MODULE__{reason: reason(), message: String.t()}

  @impl true
  @spec exception(keyword()) :: t()
  def exception(opts) do
    reason = Keyword.fetch!(opts, :reason)
    message = Keyword.get_lazy(opts, :message, fn -> describe(reason) end)
    %__MODULE__{reason: reason, message: message}
  end

  defp describe(:timeout), do: "soffice did not answer in time"
  defp describe(:closed), do: "soffice closed the connection"
  defp describe(:unavailable), do: "the pool is not running"
  defp describe(:overloaded), do: "the pool queue is full"
  defp describe(:protocol_error), do: "the exchange with soffice went wrong; see the log"
  defp describe(reason), do: "socket failed: #{:inet.format_error(reason)}"
end
