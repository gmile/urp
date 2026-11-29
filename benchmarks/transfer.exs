# How fast bytes move to soffice and back, without converting anything. Up is
# one message, as a document is sent; down is a pipe in soffice's memory read
# in chunks of several sizes, as a result is.
#
#   mix run benchmarks/transfer.exs [megabytes]

alias URP.Connection

{:ok, _} = URP.start_link()

megabytes = System.argv() |> List.first("50") |> String.to_integer()
bytes = :crypto.strong_rand_bytes(megabytes * 1024 * 1024)
ms = fn fun -> fun |> :timer.tc() |> elem(0) |> div(1000) end

run = fn job ->
  {:ok, time} = URP.Pool.run(URP, :transfer, [], job)
  time
end

best = fn job -> Enum.min(for _ <- 1..3, do: run.(job)) end

up = fn conn ->
  ms.(fn ->
    Connection.call(
      conn,
      conn.service_manager,
      "com.sun.star.lang.XMultiComponentFactory",
      4,
      [
        {:string, "com.sun.star.io.SequenceInputStream"},
        {{:sequence, :any}, [{:bytes, bytes}]},
        {{:interface, "com.sun.star.uno.XComponentContext"}, conn.context}
      ],
      {:interface, "com.sun.star.uno.XInterface"}
    )
  end)
end

down = fn chunk ->
  fn conn ->
    pipe =
      Connection.call(
        conn,
        conn.service_manager,
        "com.sun.star.lang.XMultiComponentFactory",
        3,
        [
          {:string, "com.sun.star.io.Pipe"},
          {{:interface, "com.sun.star.uno.XComponentContext"}, conn.context}
        ],
        {:interface, "com.sun.star.uno.XInterface"}
      )

    Connection.call(conn, pipe, "com.sun.star.io.XOutputStream", 3, [bytes: bytes], :void)

    ms.(fn ->
      Enum.each(0..(byte_size(bytes) - 1)//chunk, fn at ->
        Connection.call(
          conn,
          pipe,
          "com.sun.star.io.XInputStream",
          3,
          [long: min(chunk, byte_size(bytes) - at)],
          [:long, :bytes]
        )
      end)
    end)
  end
end

IO.puts("#{megabytes} MiB up in one message: #{best.(up)} ms\n\ndown, by chunk:")

for kib <- [64, 256, 1024, 4096] do
  IO.puts(
    String.pad_leading("#{kib} KiB", 10) <>
      String.pad_leading("#{best.(down.(kib * 1024))} ms", 10)
  )
end
