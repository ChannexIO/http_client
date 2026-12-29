defmodule HTTPClientTest.StreamTest do
  # The telemetry handlers are global, so the requests of other tests must not run in parallel.
  use ExUnit.Case, async: false

  import HTTPClientTest.LogAssertions

  alias HTTPClient.Error
  alias HTTPClient.Response

  defmodule Client do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  defmodule HTTPoisonClient do
    use HTTPClient, pipeline: :steps
  end

  setup do
    ambush = Ambush.open()
    {:ok, ambush: ambush, url: "http://localhost:#{ambush.port}/"}
  end

  describe ":max_body" do
    test "returns a body up to the limit, with all steps", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_json(&1, ~s({"a":1})))
      assert {:ok, %Response{status: 200, body: %{"a" => 1}}} = Client.get(url, [], max_body: 7)
    end

    test "stops over the limit, with no repeat", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_json(&1, ~s({"a":1})))

      assert {:error, %Error{kind: :body_too_large}} =
               Client.get(url, [], max_body: 6, retry: :always)

      assert length(Ambush.requests(ambush)) == 1
    end
  end

  describe ":max_body with a compressed body" do
    test "also limits the bytes after decompression", %{ambush: ambush, url: url} do
      plain = String.duplicate("a", 10_000)
      Ambush.expect(ambush, "GET", "/", &send_gzip(&1, plain))

      assert {:ok, %Response{body: ^plain}} = Client.get(url, [], max_body: 10_000)

      assert {:error, %Error{kind: :body_too_large, response: %Response{status: 200}}} =
               Client.get(url, [], max_body: 9_999, retry: :always)

      assert length(Ambush.requests(ambush)) == 2
    end

    test "stops a small body that holds a very large one", %{ambush: ambush, url: url} do
      packed = :zlib.gzip(:binary.copy(<<0>>, 20_000_000))
      assert byte_size(packed) < 100_000

      for {header, value} <- [{"content-encoding", "gzip"}, {"content-type", "application/gzip"}] do
        Ambush.expect(ambush, "GET", "/", fn conn ->
          conn
          |> Plug.Conn.put_resp_header(header, value)
          |> Plug.Conn.send_resp(200, packed)
        end)

        assert {:error, %Error{kind: :body_too_large}} = Client.get(url, [], max_body: 100_000)
      end
    end

    test "covers deflate with and without the zlib header", %{ambush: ambush, url: url} do
      plain = String.duplicate("a", 10_000)

      for packed <- [:zlib.compress(plain), :zlib.zip(plain)] do
        Ambush.expect(ambush, "GET", "/", fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "deflate")
          |> Plug.Conn.send_resp(200, packed)
        end)

        assert {:ok, %Response{body: ^plain}} = Client.get(url, [], max_body: 10_000)
        assert {:error, %Error{kind: :body_too_large}} = Client.get(url, [], max_body: 9_999)
      end
    end
  end

  describe ":into" do
    test "gives each chunk to the function, and does not decode", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_chunks(&1, 200, ["[1,", "2]"]))

      assert {:ok, %Response{status: 200, body: chunks}} = Client.get(url, [], into: collect())
      assert chunks |> Enum.reverse() |> Enum.join() == "[1,2]"

      assert {:ok, %Response{body: "[1,2]"}} =
               Client.get(url, [], into: {"", &{:cont, &2 <> &1}})
    end

    test "asks for no compression", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, "data"))
      Client.get(url, [], into: collect())

      assert [%{headers: headers}] = Ambush.requests(ambush)
      assert List.keyfind(headers, "accept-encoding", 0) == {"accept-encoding", "identity"}
    end

    test "gets the plain body when the server compresses it", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_gzip(&1, "plain data"))

      assert {:ok, %Response{body: ["plain data"], headers: headers}} =
               Client.get(url, [], into: collect())

      refute List.keymember?(headers, "content-encoding", 0)
    end

    test "can stop early", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_chunks(&1, 200, ["one", "two"]))

      assert {:ok, %Response{body: :stopped}} =
               Client.get(url, [], into: {nil, fn _chunk, _acc -> {:halt, :stopped} end})
    end

    test "gets no body of a redirect or an error status", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "/file")
        |> Plug.Conn.send_resp(302, "moved")
      end)

      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Ambush.expect(ambush, "GET", "/file", fn conn ->
        case Agent.get_and_update(counter, &{&1, &1 + 1}) do
          0 -> Plug.Conn.send_resp(conn, 503, "busy")
          _ -> Plug.Conn.send_resp(conn, 200, "file")
        end
      end)

      assert_log("got response with status 503", fn ->
        assert {:ok, %Response{body: ["file"]}} =
                 Client.get(url, [], into: collect(), retry: [delay: 1])
      end)

      Ambush.expect(ambush, "GET", "/none", &send_json(&1, 404, ~s({"error":1})))

      assert {:ok, %Response{status: 404, body: %{"error" => 1}}} =
               Client.get(url <> "none", [], into: collect())
    end

    test "does not repeat after the first chunk" do
      {url, counter} = broken_server()
      parent = self()
      into = {nil, fn chunk, acc -> {:cont, send(parent, {:chunk, chunk}) && acc} end}

      refute_log("retry", fn ->
        assert {:error, %Error{}} = Client.get(url, [], into: into, retry: [delay: 1])
      end)

      assert_received {:chunk, "half"}
      refute_received {:chunk, _}
      assert :counters.get(counter, 1) == 1
    end

    test "obeys :max_body", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_chunks(&1, 200, ["one", "two"]))

      assert {:error, %Error{kind: :body_too_large}} =
               Client.get(url, [], into: collect(), max_body: 5)
    end

    test "lets an exception of the function through", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, "data"))

      assert_raise RuntimeError, "from the caller", fn ->
        Client.get(url, [], into: {nil, fn _, _ -> raise "from the caller" end})
      end
    end
  end

  test "wrong options raise before the request", %{url: url} do
    for options <- [[max_body: -1], [max_body: "5"], [into: []], [into: {nil, & &1}]] do
      assert_raise ArgumentError, ~r/invalid value for :(max_body|into) option/, fn ->
        Client.get(url, [], options)
      end
    end

    assert_raise ArgumentError, ~r/only the Finch adapter/, fn ->
      HTTPoisonClient.get(url, [], max_body: 5)
    end
  end

  defp collect, do: {[], &{:cont, [&1 | &2]}}

  defp send_json(conn, status \\ 200, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, body)
  end

  defp send_chunks(conn, status, chunks) do
    conn =
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_chunked(status)

    Enum.reduce(chunks, conn, fn chunk, conn ->
      {:ok, conn} = Plug.Conn.chunk(conn, chunk)
      conn
    end)
  end

  # Sends half of the promised body, then closes the connection.
  defp broken_server do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    counter = :counters.new(1, [])
    start_supervised!({Task, fn -> serve_half(listener, counter) end})
    {"http://localhost:#{port}/", counter}
  end

  defp serve_half(listener, counter) do
    {:ok, socket} = :gen_tcp.accept(listener)
    :counters.add(counter, 1, 1)
    {:ok, _request} = :gen_tcp.recv(socket, 0)
    :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 8\r\n\r\nhalf")
    :gen_tcp.close(socket)
    serve_half(listener, counter)
  end

  defp send_gzip(conn, body) do
    conn
    |> Plug.Conn.put_resp_header("content-encoding", "gzip")
    |> Plug.Conn.send_resp(200, :zlib.gzip(body))
  end
end
