defmodule HTTPClientTest.DeadlineTest do
  # The telemetry handlers are global, so the requests of other tests must not run in parallel.
  use ExUnit.Case, async: false

  import HTTPClientTest.LogAssertions

  alias HTTPClient.Error
  alias HTTPClient.Response

  defmodule Client do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  setup do
    ambush = Ambush.open()
    {:ok, ambush: ambush, url: "http://localhost:#{ambush.port}/"}
  end

  describe ":deadline" do
    test "returns the last result when the next delay ends too late", %{ambush: ambush, url: url} do
      Ambush.stub(ambush, "GET", "/", &rate_limited(&1, "30"))
      options = [deadline: 2_000, retry: [condition_step: &rate_limited?/1]]

      assert {time, {:ok, %Response{status: 429}}} = timed(fn -> Client.get(url, [], options) end)
      assert time < 1_000
      assert length(Ambush.requests(ambush)) == 1
    end

    test "repeats while the delays fit", %{ambush: ambush, url: url} do
      Ambush.stub(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 503, ""))
      options = [deadline: 5_000, retry: [max_retries: 2, delay: 1]]

      assert_log("Will retry in 1ms, 1 attempt left", fn ->
        assert {:ok, %Response{status: 503}} = Client.get(url, [], options)
      end)

      assert length(Ambush.requests(ambush)) == 3
    end

    test "stops an attempt at the end time, with no repeat", %{ambush: ambush, url: url} do
      Ambush.stub(ambush, "GET", "/", &slow(&1, 1_500))
      options = [deadline: 200, retry: :always]

      assert {time, {:error, %Error{kind: :deadline}}} =
               timed(fn -> Client.get(url, [], options) end)

      assert time < 1_000
      assert length(Ambush.requests(ambush)) == 1
    end

    test "keeps a shorter :request_timeout of the caller", %{ambush: ambush, url: url} do
      Ambush.stub(ambush, "GET", "/", &slow(&1, 600))
      options = [deadline: 5_000, request_timeout: 100, retry: false]

      assert {:error, %Error{kind: :timeout}} = Client.get(url, [], options)
    end

    test "raises on a wrong value", %{url: url} do
      assert_raise ArgumentError, ~r/invalid value for :deadline option/, fn ->
        Client.get(url, [], deadline: :soon)
      end
    end
  end

  test "a response keeps the trailers of the server" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    start_supervised!({Task, fn -> serve_trailers(listener) end})

    assert {:ok, %Response{status: 200, body: "data", trailers: trailers}} =
             Client.get("http://localhost:#{port}/", [], [])

    assert trailers == [{"x-checksum", "abc"}]
  end

  defp serve_trailers(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, _request} = :gen_tcp.recv(socket, 0)

    :gen_tcp.send(socket, [
      "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ntrailer: X-Checksum\r\n\r\n",
      "4\r\ndata\r\n0\r\nX-Checksum: abc\r\n\r\n"
    ])

    :gen_tcp.close(socket)
  end

  defp timed(fun) do
    started_at = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started_at, result}
  end

  defp rate_limited(conn, seconds) do
    conn
    |> Plug.Conn.put_resp_header("retry-after", seconds)
    |> Plug.Conn.send_resp(429, "")
  end

  defp rate_limited?({_request, response}), do: response.status == 429

  defp slow(conn, milliseconds) do
    Process.sleep(milliseconds)
    Plug.Conn.send_resp(conn, 200, "late")
  end
end
