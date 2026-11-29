defmodule URP.ErrorTest do
  use ExUnit.Case, async: true

  alias URP.Connection

  defp socket_pair do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listen, 1_000)
    :gen_tcp.close(listen)

    on_exit(fn ->
      :gen_tcp.close(client)
      :gen_tcp.close(server)
    end)

    {client, server}
  end

  describe inspect(&Connection.recv_block/3) do
    test "returns the payload of a well-formed block" do
      {client, server} = socket_pair()
      payload = "a reply"

      :ok = :gen_tcp.send(server, [<<byte_size(payload)::32, 1::32>>, payload])

      assert Connection.recv_block(client, 1_000) == {1, payload}
    end

    test "raises with reason :timeout when soffice stops answering" do
      {client, _server} = socket_pair()

      error = assert_raise(URP.Error, fn -> Connection.recv_block(client, 10) end)

      assert error.reason == :timeout
      assert Exception.message(error) == "soffice did not answer in time"
    end

    test "raises with reason :closed when soffice hangs up" do
      {client, server} = socket_pair()
      :gen_tcp.close(server)

      assert %URP.Error{reason: :closed} =
               assert_raise(URP.Error, fn -> Connection.recv_block(client, 1_000) end)
    end

    test "raises with reason :closed while reading the body of an announced frame" do
      {client, server} = socket_pair()

      # Announce 64 bytes, deliver 4, then hang up.
      :ok = :gen_tcp.send(server, [<<64::32, 1::32>>, "abcd"])
      :gen_tcp.close(server)

      assert %URP.Error{reason: :closed} =
               assert_raise(URP.Error, fn -> Connection.recv_block(client, 1_000) end)
    end

    test "raises :protocol_error when a block is empty or exceeds the maximum frame size" do
      {client, server} = socket_pair()
      :ok = :gen_tcp.send(server, <<0::32, 1::32>>)

      assert %URP.Error{reason: :protocol_error} =
               assert_raise(URP.Error, ~r/unreadable URP block header/, fn ->
                 Connection.recv_block(client, 1_000)
               end)

      {client2, server2} = socket_pair()
      :ok = :gen_tcp.send(server2, <<1024::32, 1::32>>)

      assert %URP.Error{reason: :protocol_error} =
               assert_raise(URP.Error, ~r/unreadable URP block header/, fn ->
                 Connection.recv_block(client2, 1_000, 64)
               end)
    end
  end

  describe inspect(&Connection.send_block/2) do
    test "raises when the socket is gone" do
      {client, server} = socket_pair()
      :gen_tcp.close(server)
      :gen_tcp.close(client)

      error = assert_raise(URP.Error, fn -> Connection.send_block(client, "a request") end)

      assert is_atom(error.reason)
    end
  end

  describe inspect(&URP.Error.exception/1) do
    test "explains each structured reason" do
      assert Exception.message(URP.Error.exception(reason: :timeout)) ==
               "soffice did not answer in time"

      assert Exception.message(URP.Error.exception(reason: :closed)) ==
               "soffice closed the connection"

      assert Exception.message(URP.Error.exception(reason: :unavailable)) ==
               "the pool is not running"

      assert Exception.message(URP.Error.exception(reason: :overloaded)) ==
               "the pool queue is full"

      assert Exception.message(URP.Error.exception(reason: :protocol_error)) =~
               "went wrong"

      assert Exception.message(URP.Error.exception(reason: :econnreset)) ==
               "socket failed: connection reset by peer"

      assert Exception.message(URP.Error.exception(reason: :uno, message: "bad filter")) ==
               "bad filter"
    end
  end
end
