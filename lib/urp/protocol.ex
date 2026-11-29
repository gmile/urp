defmodule URP.Protocol do
  @moduledoc false

  # The binary URP (UNO Remote Protocol) wire format: frames, message headers
  # and the handful of UNO types the client marshals.
  #
  # Outgoing messages spell out type, object and thread in full (uncached).
  # `soffice` uses both omission and numbered cache slots; `reader/0` tracks
  # what it has cached on a connection.
  #
  # References: binaryurp/source/{reader,writer,marshal,unmarshal}.cxx and
  # include/typelib/typeclass.h in LibreOffice core.

  import Bitwise

  @uncached 0xFFFF
  @named 0x80

  # UNO TypeClass — include/typelib/typeclass.h
  @void 0
  @boolean 2
  @long 6
  @hyper 8
  @string 12
  @any 14
  @struct 17
  @sequence 20
  @interface 22

  @object {:interface, "com.sun.star.uno.XInterface"}
  @max_frame_size 32 * 1024 * 1024

  @any_types %{
    @void => :void,
    @boolean => :boolean,
    @long => :long,
    @hyper => :hyper,
    @string => :string
  }

  @type type ::
          :void
          | :boolean
          | :long
          | :hyper
          | :string
          | :any
          | :bytes
          | :type
          | {:interface, String.t()}
          | {:sequence, type()}
          | {:struct, String.t(), [type()]}

  @type reader :: %{
          types: %{non_neg_integer() => String.t()},
          oids: %{non_neg_integer() => String.t()}
        }

  @type message ::
          {:reply, binary()}
          | {:exception, String.t()}
          | {:dirty_exception, String.t()}
          | {:request, non_neg_integer()}

  @spec reader() :: reader()
  def reader, do: %{types: %{}, oids: %{}}

  ## Frames

  @spec send_frame(:gen_tcp.socket(), iodata()) :: :ok
  def send_frame(sock, payload) do
    case :gen_tcp.send(sock, [<<IO.iodata_length(payload)::32, 1::32>>, payload]) do
      :ok -> :ok
      {:error, reason} -> raise URP.Error, reason: reason
    end
  end

  @spec recv_block(:gen_tcp.socket(), timeout(), pos_integer()) :: {pos_integer(), binary()}
  def recv_block(sock, timeout, max_size \\ @max_frame_size) do
    case recv(sock, 8, timeout) do
      <<size::32, count::32>> when size > 0 and size <= max_size and count >= 1 ->
        {count, recv(sock, size, timeout)}

      header ->
        raise "URP: unreadable block header #{inspect(header)}"
    end
  end

  defp recv(sock, size, timeout) do
    case :gen_tcp.recv(sock, size, timeout) do
      {:ok, payload} -> payload
      {:error, reason} -> raise URP.Error, reason: reason
    end
  end

  ## Outgoing requests

  @spec header(byte(), String.t(), String.t(), binary()) :: iodata()
  def header(function, type, oid, tid) do
    [
      <<1::1, 1::1, 1::1, 1::1, 1::1, 0::3, function>>,
      type_tag({:interface, type}),
      enc_str(oid),
      <<@uncached::16>>,
      enc_str(tid),
      <<@uncached::16>>
    ]
  end

  @spec request(byte(), String.t(), String.t(), binary(), [{type(), term()}]) :: iodata()
  def request(function, type, oid, tid, args) do
    [
      header(function, type, oid, tid),
      encode(@object, nil),
      for({type, value} <- args, do: encode(type, value))
    ]
  end

  ## Incoming messages

  @spec decode_block(binary(), pos_integer(), reader()) :: {[message()], reader()}
  def decode_block(payload, 1, reader) do
    {message, reader} = decode_message(payload, reader)
    {[message], reader}
  end

  def decode_block(payload, count, reader) when count > 1 do
    case decode_request_prefix(payload, reader) do
      {{:request, 2} = msg, rest, reader} ->
        {msgs, reader} = decode_block(rest, count - 1, reader)
        {[msg | msgs], reader}

      other ->
        raise "URP: unsupported message inside multi-message block: #{inspect(other)}"
    end
  end

  @spec decode_message(binary(), reader()) :: {message(), reader()}
  def decode_message(<<1::1, 0::1, exception::1, _::1, tid::1, _::3, rest::binary>>, reader) do
    rest = skip_tid(tid, rest)
    if exception == 1, do: decode_exception(rest, reader), else: {{:reply, rest}, reader}
  end

  def decode_message(frame, reader) do
    {message, _rest, reader} = decode_request_prefix(frame, reader)
    {message, reader}
  end

  defp decode_request_prefix(
         <<1::1, 1::1, type::1, oid::1, tid::1, wide::1, _::1, more::1, rest::binary>>,
         reader
       ) do
    rest = binary_part(rest, more, byte_size(rest) - more)
    bits = if wide == 1, do: 16, else: 8
    <<function::size(^bits), rest::binary>> = rest
    {rest, reader} = skip(type, rest, reader, &dec_type/2)
    {rest, reader} = skip(oid, rest, reader, &decode(@object, &1, &2))
    {{:request, function}, skip_tid(tid, rest), reader}
  end

  defp decode_request_prefix(<<0::1, 0::1, function::6, rest::binary>>, reader),
    do: {{:request, function}, rest, reader}

  defp decode_request_prefix(<<0::1, 1::1, function::14, rest::binary>>, reader),
    do: {{:request, function}, rest, reader}

  defp skip(0, rest, reader, _fun), do: {rest, reader}

  defp skip(1, rest, reader, fun) do
    {_value, rest, reader} = fun.(rest, reader)
    {rest, reader}
  end

  defp skip_tid(0, rest), do: rest

  defp skip_tid(1, rest) do
    {_tid, <<_slot::16, rest::binary>>} = dec_str(rest)
    rest
  end

  # Derived exceptions append fields we cannot parse without their type
  # description; flag them dirty so the connection reconnects instead of risking
  # a desynchronised reader cache.
  defp decode_exception(rest, reader) do
    {{_class, name}, rest, reader} = dec_type(rest, reader)
    {message, rest} = dec_str(rest)
    {_context, rest, reader} = decode(@object, rest, reader)
    message = if message == "", do: name || "UNO exception", else: message
    tag = if rest == <<>>, do: :exception, else: :dirty_exception
    {{tag, message}, reader}
  end

  ## Values

  @spec encode(type(), term()) :: iodata()
  def encode(:void, _value), do: []
  def encode(:boolean, value), do: if(value, do: <<1>>, else: <<0>>)
  def encode(:long, value), do: <<value::32-signed>>
  def encode(:hyper, value), do: <<value::64-signed>>
  def encode(:string, value), do: enc_str(value)
  def encode(:bytes, value), do: [enc_count(byte_size(value)), value]
  def encode(:type, name), do: type_tag({:interface, name})
  def encode(:any, {type, value}), do: [type_tag(type), encode(type, value)]
  def encode({:interface, _name}, nil), do: <<0, @uncached::16>>
  def encode({:interface, _name}, oid), do: [enc_str(oid), <<@uncached::16>>]

  def encode({:sequence, type}, values),
    do: [enc_count(length(values)) | Enum.map(values, &encode(type, &1))]

  def encode({:struct, _name, types}, values) when length(types) == length(values),
    do: Enum.zip_with(types, values, &encode/2)

  @spec decode(type(), binary(), reader()) :: {term(), binary(), reader()}
  def decode(:void, rest, reader), do: {nil, rest, reader}
  def decode(:boolean, <<value, rest::binary>>, reader), do: {value != 0, rest, reader}
  def decode(:long, <<value::32-signed, rest::binary>>, reader), do: {value, rest, reader}
  def decode(:hyper, <<value::64-signed, rest::binary>>, reader), do: {value, rest, reader}

  def decode(type, binary, reader) when type in [:string, :bytes] do
    {value, rest} = dec_str(binary)
    {value, rest, reader}
  end

  def decode({:interface, _name}, binary, reader) do
    case dec_str(binary) do
      {"", <<@uncached::16, rest::binary>>} -> {nil, rest, reader}
      {"", <<slot::16, rest::binary>>} -> {Map.fetch!(reader.oids, slot), rest, reader}
      {oid, <<@uncached::16, rest::binary>>} -> {oid, rest, reader}
      {oid, <<slot::16, rest::binary>>} -> {oid, rest, put_in(reader.oids[slot], oid)}
    end
  end

  def decode({:sequence, type}, binary, reader) do
    {count, rest} = dec_count(binary)

    {values, {rest, reader}} =
      Enum.map_reduce(1..count//1, {rest, reader}, fn _index, {rest, reader} ->
        {value, rest, reader} = decode(type, rest, reader)
        {value, {rest, reader}}
      end)

    {values, rest, reader}
  end

  @spec decode_any(binary(), reader()) :: {term(), String.t() | nil, binary(), reader()}
  def decode_any(binary, reader) do
    case dec_type(binary, reader) do
      {{@interface, name}, rest, reader} ->
        {oid, rest, reader} = decode(@object, rest, reader)
        {oid, name, rest, reader}

      {{class, _name}, rest, reader} when is_map_key(@any_types, class) ->
        {value, rest, reader} = decode(@any_types[class], rest, reader)
        {value, nil, rest, reader}

      {{other, _name}, _rest, _reader} ->
        raise "URP: cannot decode an any holding type class #{other}"
    end
  end

  defp dec_type(<<class, rest::binary>>, reader) when class <= @any,
    do: {{class, nil}, rest, reader}

  defp dec_type(<<1::1, class::7, slot::16, rest::binary>>, reader) do
    {name, rest} = dec_str(rest)
    reader = if slot == @uncached, do: reader, else: put_in(reader.types[slot], name)
    {{class, name}, rest, reader}
  end

  defp dec_type(<<class, slot::16, rest::binary>>, reader),
    do: {{class, Map.fetch!(reader.types, slot)}, rest, reader}

  defp type_tag(:void), do: <<@void>>
  defp type_tag(:boolean), do: <<@boolean>>
  defp type_tag(:long), do: <<@long>>
  defp type_tag(:hyper), do: <<@hyper>>
  defp type_tag(:string), do: <<@string>>
  defp type_tag(:any), do: <<@any>>
  defp type_tag(:bytes), do: named_tag(@sequence, "[]byte")
  defp type_tag({:interface, name}), do: named_tag(@interface, name)
  defp type_tag({:struct, name, _types}), do: named_tag(@struct, name)
  defp type_tag({:sequence, _type} = type), do: named_tag(@sequence, type_name(type))

  defp named_tag(class, name), do: [<<class ||| @named, @uncached::16>>, enc_str(name)]

  defp type_name({:sequence, type}), do: "[]" <> type_name(type)
  defp type_name({:struct, name, _types}), do: name
  defp type_name({:interface, name}), do: name
  defp type_name(:bytes), do: "[]byte"
  defp type_name(type), do: Atom.to_string(type)

  ## Compressed lengths — binaryurp/source/marshal.cxx

  @spec enc_str(binary()) :: binary()
  def enc_str(s), do: enc_count(byte_size(s)) <> s

  @spec enc_count(non_neg_integer()) :: binary()
  def enc_count(count) when count < 0xFF, do: <<count>>
  def enc_count(count), do: <<0xFF, count::32>>

  @spec dec_str(binary()) :: {binary(), binary()}
  def dec_str(binary) do
    {length, rest} = dec_count(binary)
    <<string::binary-size(^length), rest::binary>> = rest
    {string, rest}
  end

  defp dec_count(<<0xFF, count::32, rest::binary>>), do: {count, rest}
  defp dec_count(<<count, rest::binary>>), do: {count, rest}
end
