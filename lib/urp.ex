defmodule URP do
  @moduledoc """
  Pure Elixir client for document conversion via LibreOffice's UNO Remote Protocol.

  Talks directly to a `soffice` process over TCP.

  ## Setup

  Add `URP` to your application's supervision tree:

      # lib/my_app/application.ex
      children = [
        {URP, host: "soffice", port: 2002, pool_size: 2}
      ]

  All options are optional; with defaults (`URP` in `children`) it connects to
  `localhost:2002` with a pool of one connection. For several `soffice`
  instances, start named pools and pass `:pool` on each call:

      children = [
        {URP, name: MyApp.WriterURP, host: "soffice-writer"},
        {URP, name: MyApp.CalcURP, host: "soffice-calc"}
      ]

      URP.convert(path, filter: "calc_pdf_Export", pool: MyApp.CalcURP)

  If a pool's `:host` resolves to several addresses, its connections are spread
  evenly across them and reconciled automatically as DNS changes (set
  `pool_size: :auto` to maintain one connection per resolved address as pods
  scale up or down). URP runs at most one job at a time against any given
  `soffice` process, across pools on the same node and across connected Erlang
  nodes; connections and document I/O stay local to each node.

  ## Calls that outlive `:timeout`

  `soffice` cannot be told to stop: it finishes every call it was sent, and
  keeps a document it loaded until it is told to close it. So each connection
  is a process of its own that sees a job through. A caller waits `:timeout`
  and then gets `{:error, %URP.Error{reason: :timeout}}`, while the connection
  waits for `soffice`, closes the document, frees what it held and only then
  takes another job. It reconnects only if `soffice` says nothing for the whole
  `:drain_timeout`. See `URP.Telemetry` for the event this emits.

  ## Errors

  Every failure returns `{:error, %URP.Error{reason: reason, message: message}}`.
  `:uno` and `:io` mean this one job failed (the next call may well succeed);
  `:timeout`, `:closed`, `:unavailable`, `:overloaded`, `:protocol_error` or a
  POSIX atom mean there was no answer to be had.

      case URP.convert(path, filter: "writer_pdf_Export", output: pdf) do
        {:ok, ^pdf} -> :converted
        {:error, %URP.Error{reason: reason}} when reason in [:uno, :io] -> {:refused, reason}
        {:error, %URP.Error{reason: reason}} -> {:unavailable, reason}
      end

  `convert!/2` returns the bare result and raises `URP.Error`.

  ## Diagnostics

  `version/1`, `filters/1` and `status/1` inspect `soffice` and the local pool.
  Each takes `:pool` and `:timeout`.

  ## Testing

  See `URP.Test` for stubbing conversions without a `soffice`.
  """

  @typedoc "Why a call failed; see `URP.Error`."
  @type error :: URP.Error.t()

  @type setting :: {String.t(), String.t(), boolean() | integer() | String.t()}
  @type output :: :binary | Path.t()

  @typedoc "Point-in-time snapshot of a pool's connections and queue."
  @type status :: %{
          connections: non_neg_integer(),
          connected: non_neg_integer(),
          ready: non_neg_integer(),
          busy: non_neg_integer(),
          queued: non_neg_integer()
        }

  @server {:or, [:atom, :pid, {:tuple, [:atom, :any]}, {:tuple, [:atom, :atom, :any]}]}

  @doc """
  Start a URP pool supervisor linked to the caller.

  ## Options

  #{NimbleOptions.docs(URP.Pool.options_schema())}
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    opts |> Keyword.put_new(:name, __MODULE__) |> URP.Pool.start_link()
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    opts = Keyword.put_new(opts, :name, __MODULE__)

    %{
      id: Keyword.fetch!(opts, :name),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @query_options NimbleOptions.new!(
                   pool: [type: @server, default: __MODULE__],
                   timeout: [type: :timeout, default: 120_000]
                 )

  @doc "The soffice version, such as `\"26.2.0.3\"`."
  @spec version(keyword()) :: {:ok, String.t()} | {:error, error()}
  def version(opts \\ []), do: query(:version, opts)

  @doc "Every filter soffice knows, such as `\"writer_pdf_Export\"`; any can be passed as `:filter`."
  @spec filters(keyword()) :: {:ok, [String.t()]} | {:error, error()}
  def filters(opts \\ []), do: query(:filters, opts)

  @doc "Snapshot of a pool's connections (`:connections`, `:connected`, `:ready`, `:busy`) and `:queued` callers."
  @spec status(keyword()) :: {:ok, status()} | {:error, error()}
  def status(opts \\ []), do: query(:status, opts)

  defp query(operation, opts) do
    {pool, opts} = opts |> NimbleOptions.validate!(@query_options) |> Keyword.pop!(:pool)

    if operation == :status,
      do: URP.Pool.status(pool, opts),
      else: URP.Pool.run(pool, operation, opts, &apply(URP.Bridge, operation, [&1]))
  end

  @scalar {:or, [:boolean, :integer, :string]}

  @convert_options NimbleOptions.new!(
                     filter: [
                       type: :string,
                       required: true,
                       doc:
                         "Export filter name, such as `\"writer_pdf_Export\"`, `\"calc_pdf_Export\"`, " <>
                           "`\"impress_pdf_Export\"` or `\"Markdown\"`."
                     ],
                     filter_data: [
                       type: :keyword_list,
                       keys: [*: [type: @scalar]],
                       default: [],
                       doc: """
                       Filter-specific export options, with boolean, integer or string values. \
                       For PDF filters, see [PDF export options](https://wiki.documentfoundation.org/API/Tutorials/PDF_export) \
                       (e.g. `[UseLosslessCompression: true, ExportFormFields: false]`).
                       """
                     ],
                     output: [
                       type: {:or, [{:in, [:binary]}, :string]},
                       type_doc: "`t:output/0`",
                       default: :binary,
                       doc: """
                       Where the converted document goes.

                         * `:binary` (default) — returns `{:ok, bytes}`
                         * a path — written there; returns `{:ok, path}`
                       """
                     ],
                     pool: [
                       type: @server,
                       type_doc: "`t:GenServer.server/0`",
                       default: __MODULE__,
                       doc: "Pool to use, defaulting to `URP`."
                     ],
                     timeout: [
                       type: :timeout,
                       default: 120_000,
                       doc:
                         "How long to wait for the result, in ms: for a connection to come free " <>
                           "and then for the conversion."
                     ]
                   )

  @doc """
  Convert a document via LibreOffice.

  `input` is a file path or `{:binary, bytes}` for a document already in
  memory. Either way it is sent over the socket, and `soffice` loads it from
  memory and exports into memory, so nothing is shared with it on disk.

  ## Options

  #{NimbleOptions.docs(@convert_options)}

  ## Examples

      {:ok, "/tmp/out.pdf"} =
        URP.convert("/tmp/report.docx", filter: "writer_pdf_Export", output: "/tmp/out.pdf")

      {:ok, pdf_bytes} =
        URP.convert({:binary, docx_bytes}, filter: "writer_pdf_Export")

  Options are checked before anything is sent:

      iex> URP.convert({:binary, "bytes"}, output: :binary)
      ** (NimbleOptions.ValidationError) required :filter option not found, received options: [:output]
  """
  @spec convert(Path.t() | {:binary, binary()}, keyword()) ::
          {:ok, Path.t() | binary()} | {:error, error()}
  def convert(input, opts)
      when is_binary(input) or
             (is_tuple(input) and tuple_size(input) == 2 and elem(input, 0) == :binary and
                is_binary(elem(input, 1))) do
    validated = NimbleOptions.validate!(opts, @convert_options)

    with :error <- URP.Test.__fetch_stub__() do
      {output, validated} = Keyword.pop!(validated, :output)
      {pool, validated} = Keyword.pop!(validated, :pool)
      {pool_opts, job_opts} = Keyword.split(validated, [:timeout])

      URP.Pool.run(
        pool,
        :convert,
        pool_opts,
        &URP.Bridge.convert(&1, input, output, job_opts)
      )
    else
      {:ok, stub} -> stub.(input, opts)
    end
  end

  @doc "Like `convert/2` but raises on error."
  @spec convert!(Path.t() | {:binary, binary()}, keyword()) :: Path.t() | binary()
  def convert!(input, opts), do: input |> convert(opts) |> unwrap!()

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, %URP.Error{} = error}), do: raise(error)
end
