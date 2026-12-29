defmodule HTTPClientTest.StepsTest do
  # The telemetry handlers are global, so the requests of other tests must not run in parallel.
  use ExUnit.Case, async: false

  import HTTPClientTest.LogAssertions

  alias HTTPClient.{Error, Response}
  alias HTTPClientTest.{Sleeper, TelemetryForwarder}

  setup do
    {:ok, ambush: Ambush.open()}
  end

  defmodule TestDefaultRequest do
    use HTTPClient, pipeline: :steps
  end

  defmodule TestFinchRequest do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  describe "Finch HTTP Client" do
    test "get/3 success response", %{ambush: ambush} do
      Ambush.expect_once(ambush, "GET", "/", fn conn ->
        assert conn.query_string == "a=1"
        assert {_, "text/xml"} = Enum.find(conn.req_headers, &(elem(&1, 0) == "content-type"))

        Plug.Conn.send_resp(conn, 200, "OK")
      end)

      headers = [{"Content-Type", "text/xml"}]
      options = [params: %{a: 1}]

      assert {:ok, %Response{body: "OK", status: 200}} =
               TestFinchRequest.get(endpoint(ambush), headers, options)
    end

    test "get/3 error response", %{ambush: ambush} do
      Ambush.down(ambush)

      assert_log("1 attempt left", fn ->
        assert {:error, %Error{reason: "connection refused", kind: :econnrefused}} =
                 TestFinchRequest.get(endpoint(ambush), [], retry: [delay: 1])
      end)
    end

    test "post/4 success response", %{ambush: ambush} do
      req_body = ~s({"response":"please"})
      response_body = ~s({"right":"here"})

      Ambush.expect_once(ambush, "POST", "/", fn conn ->
        assert %{"a" => "1", "b" => "2"} == URI.decode_query(conn.query_string)

        assert {_, "application/json"} =
                 Enum.find(conn.req_headers, &(elem(&1, 0) == "content-type"))

        assert {_, "Basic dXNlcm5hbWU6cGFzc3dvcmQ="} =
                 Enum.find(conn.req_headers, &(elem(&1, 0) == "authorization"))

        assert {:ok, ^req_body, conn} = Plug.Conn.read_body(conn)

        Plug.Conn.send_resp(conn, 200, response_body)
      end)

      headers = [{"content-type", "application/json"}]
      options = [params: %{a: 1, b: 2}, auth: {:basic, {"username", "password"}}]

      assert {:ok, %Response{status: 200, body: ^response_body}} =
               TestFinchRequest.post(endpoint(ambush), req_body, headers, options)
    end

    # The server did not get the request, so the repeat of a POST is safe.
    test "post/4 error response", %{ambush: ambush} do
      Ambush.down(ambush)

      assert_log("1 attempt left", fn ->
        assert {:error, %Error{reason: "connection refused", kind: :econnrefused}} =
                 TestFinchRequest.post(endpoint(ambush), "{}", [], retry: [delay: 1])
      end)
    end

    test "request/5 success response", %{ambush: ambush} do
      Ambush.expect_once(ambush, "DELETE", "/", fn conn ->
        Plug.Conn.send_resp(conn, 200, "OK")
      end)

      assert {:ok, %Response{status: 200, body: "OK"}} =
               TestFinchRequest.request(:delete, endpoint(ambush), "", [], [])
    end

    test "request/5 error response", %{ambush: ambush} do
      Ambush.down(ambush)

      assert {:error, %Error{reason: "connection refused", kind: :econnrefused}} =
               TestFinchRequest.request(:post, endpoint(ambush), "{}", [], retry: false)
    end

    test "the HTTPoison adapter sends the params one time", %{ambush: ambush} do
      Ambush.expect_once(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, "OK"))

      assert {:ok, %Response{status: 200}} =
               TestDefaultRequest.get(endpoint(ambush), [], params: [a: 1])

      assert [%{query: "a=1"}] = Ambush.requests(ambush)
    end
  end

  describe "telemetry" do
    setup %{ambush: ambush} do
      Ambush.expect_once(ambush, "GET", "/", fn conn ->
        Plug.Conn.send_resp(conn, 200, "OK")
      end)

      :ok
    end

    test "reports request events", %{ambush: ambush} do
      TelemetryForwarder.attach()

      headers = [{"content-type", "application/json"}]
      options = [params: %{a: 1, b: 2}, auth: {:basic, {"username", "password"}}]

      assert {:ok, %{status: 200}} = TestDefaultRequest.get(endpoint(ambush), headers, options)

      assert_received {:telemetry, :start, measurements, meta}
      assert is_integer(measurements.system_time)
      assert meta.adapter == HTTPClient.Adapters.HTTPoison
      assert meta.method == :get
      assert_same_url(meta.url, endpoint(ambush, "/?a=1&b=2"))

      assert meta.headers == [
               {"authorization", "[redacted]"},
               {"accept-encoding", "gzip"},
               {"content-type", "application/json"}
             ]

      assert_received {:telemetry, :stop, measurements, meta}
      assert is_integer(measurements.duration)
      assert meta.adapter == HTTPClient.Adapters.HTTPoison
      assert meta.method == :get
      assert meta.status_code == 200
      assert is_list(meta.headers)
      assert_same_url(meta.url, endpoint(ambush, "/?a=1&b=2"))
    end
  end

  describe "response" do
    test "same for all adapters", %{ambush: ambush} do
      # The server adds the current second, which can change between the two requests.
      date = Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S GMT")

      Ambush.expect(ambush, "POST", "/", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("date", date)
        |> Plug.Conn.send_resp(200, "OK")
      end)

      headers = [{"content-type", "application/json"}]
      options = [params: %{a: 1, b: 2}]
      url = endpoint(ambush)

      assert {:ok, finch_response} = TestFinchRequest.post(url, "{}", headers, options)
      assert {:ok, default_response} = TestDefaultRequest.post(url, "{}", headers, options)
      assert finch_response == default_response

      assert %Response{
               body: "OK",
               headers: _headers,
               request_url: request_url,
               status: 200
             } = default_response

      assert %{query: query} = URI.parse(request_url)
      assert %{"a" => "1", "b" => "2"} == URI.decode_query(query)
    end
  end

  describe "the :retry option after a lost connection" do
    @describetag timeout: 10_000

    test "false sends the request one time" do
      refute_log("retry", fn ->
        assert request_count(:get, retry: false) == 1
        assert request_count(:post, retry: false) == 1
      end)
    end

    test ":safe repeats a GET and not a POST" do
      assert_log("1 attempt left", fn -> assert request_count(:get, retry: :safe) == 3 end)
      refute_log("retry", fn -> assert request_count(:post, retry: :safe) == 1 end)
    end

    test ":always repeats a POST" do
      assert_log("1 attempt left", fn -> assert request_count(:post, retry: :always) == 3 end)
    end

    test "a list repeats a GET and a POST" do
      assert_log("Will retry in 1ms, 1 attempt left", fn ->
        assert request_count(:get, retry: [delay: 1]) == 3
        assert request_count(:post, retry: [delay: 1]) == 3
      end)
    end

    test "a list with exceptions: :safe repeats a GET and not a POST" do
      assert_log("Will retry in 1ms, 1 attempt left", fn ->
        assert request_count(:get, retry: [delay: 1, exceptions: :safe]) == 3
      end)

      refute_log("retry", fn ->
        assert request_count(:post, retry: [delay: 1, exceptions: :safe]) == 1
      end)
    end

    test "a POST with an idempotency-key header repeats" do
      headers = [{"Idempotency-Key", "abc"}]

      assert_log("1 attempt left", fn ->
        assert request_count(:post, headers, retry: [delay: 1, exceptions: :safe]) == 3
      end)
    end

    test "no option repeats a GET" do
      assert_log("1 attempt left", fn -> assert request_count(:get, []) == 3 end)
    end

    test "no option repeats a POST" do
      assert_log("1 attempt left", fn -> assert request_count(:post, []) == 3 end)

      # The default delay is 2 seconds, and the jitter adds up to 10%.
      assert [first, second] = Sleeper.delays()
      assert first in 2_000..2_200
      assert second in 2_000..2_200
    end

    test "a list with max_retries: 0 sends the request one time" do
      refute_log("retry", fn ->
        assert request_count(:post, retry: [max_retries: 0]) == 1
      end)
    end
  end

  describe "the :retry option after an error response" do
    @describetag timeout: 10_000

    test "false returns the first response", %{ambush: ambush} do
      Ambush.expect_once(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 503, ""))

      assert {:ok, %Response{status: 503}} =
               TestFinchRequest.get(endpoint(ambush), [], retry: false)
    end

    test ":always repeats a POST", %{ambush: ambush} do
      Ambush.expect(ambush, "POST", "/", &Plug.Conn.send_resp(&1, 503, ""))

      assert_log("got response with status 503", fn ->
        assert {:ok, %Response{status: 503}} =
                 TestFinchRequest.post(endpoint(ambush), "{}", [], retry: :always)
      end)

      assert length(Ambush.requests(ambush)) == 3
    end
  end

  describe "retry with Retry-After" do
    @describetag timeout: 10_000

    test "stops after max_retries", %{ambush: ambush} do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Ambush.expect(ambush, "GET", "/", fn conn ->
        Agent.update(counter, &(&1 + 1))

        conn
        |> Plug.Conn.put_resp_header("retry-after", "0")
        |> Plug.Conn.send_resp(429, "slow down")
      end)

      options = [retry: [condition_step: &rate_limited?/1, max_retries: 2]]

      assert_log("Will retry after 0ms", fn ->
        assert {:ok, %Response{status: 429}} = TestFinchRequest.get(endpoint(ambush), [], options)
      end)

      assert Agent.get(counter, & &1) == 3
    end

    test "returns the response when Retry-After is over max_cap", %{ambush: ambush} do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Ambush.expect(ambush, "GET", "/", fn conn ->
        Agent.update(counter, &(&1 + 1))

        conn
        |> Plug.Conn.put_resp_header("retry-after", "5")
        |> Plug.Conn.send_resp(429, "slow down")
      end)

      options = [retry: [condition_step: &rate_limited?/1, max_retries: 1, max_cap: 10]]
      started_at = System.monotonic_time(:millisecond)

      refute_log("retry", fn ->
        assert {:ok, %Response{status: 429}} = TestFinchRequest.get(endpoint(ambush), [], options)
      end)

      assert Agent.get(counter, & &1) == 1
      assert System.monotonic_time(:millisecond) - started_at < 1_000
    end

    test "a 503 sets the delay also", %{ambush: ambush} do
      Ambush.expect(ambush, "GET", "/", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "0")
        |> Plug.Conn.send_resp(503, "")
      end)

      assert_log("Will retry after 0ms", fn ->
        assert {:ok, %Response{status: 503}} = TestFinchRequest.get(endpoint(ambush), [], [])
      end)

      assert length(Ambush.requests(ambush)) == 3
    end
  end

  defp rate_limited?({_request, %Response{status: status}}), do: status == 429
  defp rate_limited?(_request_response), do: false

  defp endpoint(%{port: port}, path \\ "/"), do: "http://localhost:#{port}#{path}"

  defp assert_same_url(actual, expected) do
    actual_uri = URI.new!(actual)
    expected_uri = URI.new!(expected)

    assert %{actual_uri | query: nil} == %{expected_uri | query: nil}
    assert URI.decode_query(actual_uri.query || "") == URI.decode_query(expected_uri.query || "")
  end

  # Counts the requests that reach a host which closes each connection without an answer.
  defp request_count(method, headers \\ [], options) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    counter = :counters.new(1, [])
    host = spawn_link(fn -> close_connections(listener, counter) end)

    assert {:error, %Error{}} =
             TestFinchRequest.request(method, "http://localhost:#{port}/", "", headers, options)

    Process.unlink(host)
    Process.exit(host, :kill)
    :counters.get(counter, 1)
  end

  defp close_connections(listener, counter) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, _request} = :gen_tcp.recv(socket, 0)
    :counters.add(counter, 1, 1)
    :gen_tcp.close(socket)
    close_connections(listener, counter)
  end
end
