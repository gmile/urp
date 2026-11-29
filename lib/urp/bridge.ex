defmodule URP.Bridge do
  @moduledoc false

  # The jobs a connection runs: converting a document, applying soffice
  # configuration, and querying version/filters. Each function raises
  # `URP.Error` if it cannot go on.

  alias URP.Connection

  @config_provider "/singletons/com.sun.star.configuration.theDefaultProvider"

  @object {:interface, "com.sun.star.uno.XInterface"}
  @context {:interface, "com.sun.star.uno.XComponentContext"}
  @property {:struct, "com.sun.star.beans.PropertyValue", [:string, :long, :any, :long]}
  @named_value {:struct, "com.sun.star.beans.NamedValue", [:string, :any]}
  @properties {:sequence, @property}

  @min_long -2_147_483_648
  @max_long 2_147_483_647
  @min_hyper -9_223_372_036_854_775_808
  @max_hyper 9_223_372_036_854_775_807

  # UNO method table: `{interface, vtable_position, arg_types, return_type}`.
  @methods %{
    get_value_by_name: {"com.sun.star.uno.XComponentContext", 3, [:string], :any},
    create_instance_with_context:
      {"com.sun.star.lang.XMultiComponentFactory", 3, [:string, @context], @object},
    create_instance_with_arguments_and_context:
      {"com.sun.star.lang.XMultiComponentFactory", 4, [:string, {:sequence, :any}, @context],
       @object},
    create_instance_with_arguments:
      {"com.sun.star.lang.XMultiServiceFactory", 4, [:string, {:sequence, :any}], @object},
    load_component_from_url:
      {"com.sun.star.frame.XComponentLoader", 3, [:string, :string, :long, @properties],
       {:interface, "com.sun.star.lang.XComponent"}},
    store_to_url: {"com.sun.star.frame.XStorable", 8, [:string, @properties], :void},
    dispose: {"com.sun.star.lang.XComponent", 3, [], :void},
    get_by_name: {"com.sun.star.container.XNameAccess", 5, [:string], :any},
    get_element_names: {"com.sun.star.container.XNameAccess", 6, [], {:sequence, :string}},
    replace_by_name: {"com.sun.star.container.XNameReplace", 8, [:string, :any], :void},
    commit_changes: {"com.sun.star.util.XChangesBatch", 3, [], :void},
    read_bytes: {"com.sun.star.io.XInputStream", 3, [:long], [:long, :bytes]},
    available: {"com.sun.star.io.XInputStream", 6, [], :long}
  }

  @spec convert(Connection.t(), Path.t() | {:binary, binary()}, URP.output(), keyword()) ::
          binary() | Path.t()
  def convert(conn, input, output, opts) do
    properties = [FilterName: Keyword.fetch!(opts, :filter)] ++ filter_data(opts[:filter_data])

    load(conn, input, fn document ->
      Connection.checkpoint(conn)
      store(conn, document, properties, output)
    end)
  end

  defp filter_data(empty) when empty in [nil, []], do: []
  defp filter_data(filter_data), do: [FilterData: filter_data]

  defp load(conn, input, fun) do
    stream =
      uno(conn, conn.service_manager, :create_instance_with_arguments_and_context, [
        "com.sun.star.io.SequenceInputStream",
        [{:bytes, read(input)}],
        conn.context
      ])

    try do
      Connection.checkpoint(conn)
      props = properties(Hidden: true, InputStream: {:object, stream})

      document =
        uno(conn, conn.desktop, :load_component_from_url, ["private:stream", "_blank", 0, props]) ||
          raise URP.Error, reason: :uno, message: "soffice could not load the document"

      try do
        fun.(document)
      after
        dispose(conn, document)
      end
    after
      Connection.release(conn, stream)
    end
  end

  defp dispose(conn, document) do
    uno(conn, document, :dispose)
  rescue
    e in URP.Error -> if e.reason == :uno, do: :ok, else: reraise(e, __STACKTRACE__)
  after
    Connection.release(conn, document)
  end

  defp read({:binary, bytes}), do: bytes

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> bytes
      {:error, reason} -> io_error!("could not read file #{path}", reason)
    end
  end

  defp store(conn, document, props, output) do
    pipe = create_instance(conn, "com.sun.star.io.Pipe")

    try do
      props = properties(props ++ [OutputStream: {:object, pipe}])
      uno(conn, document, :store_to_url, ["private:stream", props])
      Connection.checkpoint(conn)
      collect(conn, pipe, output)
    after
      Connection.release(conn, pipe)
    end
  end

  defp collect(conn, pipe, :binary),
    do: pipe |> read_chunks(conn) |> Enum.to_list() |> IO.iodata_to_binary()

  # A read that does not finish must not leave a half-written file behind.
  defp collect(conn, pipe, path) when is_binary(path) do
    fd =
      case File.open(path, [:write, :binary, :raw]) do
        {:ok, fd} -> fd
        {:error, reason} -> io_error!("could not open output #{path}", reason)
      end

    try do
      Enum.each(read_chunks(pipe, conn), fn chunk ->
        with {:error, reason} <- :file.write(fd, chunk),
             do: io_error!("could not write output", reason)
      end)

      case File.close(fd) do
        :ok -> path
        {:error, reason} -> io_error!("could not close output #{path}", reason)
      end
    catch
      kind, reason ->
        _ = File.close(fd)
        File.rm(path)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp io_error!(action, reason),
    do: raise(URP.Error, reason: :io, message: "#{action}: #{:file.format_error(reason)}")

  # Not every filter closes the pipe when done, so only ask for what is known available.
  defp read_chunks(pipe, conn) do
    Stream.unfold(uno(conn, pipe, :available), fn
      left when left <= 0 ->
        nil

      left ->
        Connection.checkpoint(conn)

        case uno(conn, pipe, :read_bytes, [min(left, conn.chunk_size)]) do
          [read, chunk] when read > 0 -> {chunk, left - read}
          _ -> raise URP.Error, reason: :uno, message: "soffice ended output early"
        end
    end)
  end

  ## Settings & diagnostics

  @spec apply_settings(Connection.t(), [URP.setting()]) :: :ok
  def apply_settings(conn, settings) do
    for {path, group} <- Enum.group_by(settings, &("/" <> String.trim_leading(elem(&1, 0), "/"))) do
      access = configuration(conn, "ConfigurationUpdateAccess", path)

      for {_path, name, value} <- group,
          do: uno(conn, access, :replace_by_name, [name, any(value)])

      uno(conn, access, :commit_changes)
    end

    :ok
  end

  @spec version(Connection.t()) :: String.t()
  def version(conn) do
    access = configuration(conn, "ConfigurationAccess", "/org.openoffice.Setup/Product")
    uno(conn, access, :get_by_name, ["ooSetupVersionAboutBox"])
  end

  @spec filters(Connection.t()) :: [String.t()]
  def filters(conn),
    do:
      uno(conn, create_instance(conn, "com.sun.star.document.FilterFactory"), :get_element_names)

  defp configuration(conn, service, nodepath) do
    provider = uno(conn, conn.context, :get_value_by_name, [@config_provider])

    uno(conn, provider, :create_instance_with_arguments, [
      "com.sun.star.configuration." <> service,
      named_values(nodepath: nodepath)
    ])
  end

  ## UNO marshalling

  defp uno(conn, object, method, args \\ []) do
    {interface, position, types, returns} = Map.fetch!(@methods, method)
    true = length(types) == length(args)
    Connection.call(conn, object, interface, position, Enum.zip(types, args), returns)
  end

  defp create_instance(conn, service),
    do: uno(conn, conn.service_manager, :create_instance_with_context, [service, conn.context])

  defp properties(props), do: for({name, value} <- props, do: [to_string(name), 0, any(value), 0])

  defp named_values(values),
    do: for({name, value} <- values, do: {@named_value, [to_string(name), any(value)]})

  defp any(value) when is_boolean(value), do: {:boolean, value}
  defp any(value) when is_integer(value) and value in @min_long..@max_long, do: {:long, value}
  defp any(value) when is_integer(value) and value in @min_hyper..@max_hyper, do: {:hyper, value}
  defp any(value) when is_binary(value), do: {:string, value}
  defp any(value) when is_list(value), do: {@properties, properties(value)}
  defp any({:object, oid}), do: {@object, oid}
end
