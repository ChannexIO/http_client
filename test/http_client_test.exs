defmodule HTTPClientTest do
  use ExUnit.Case, async: true

  doctest HTTPClient

  alias HTTPClient.Error
  alias HTTPClient.Response
  alias HTTPClientTest.TelemetryForwarder

  setup do
    {:ok, ambush: Ambush.open()}
  end

  defmodule TestDefaultRequest do
    use HTTPClient
  end

  defmodule TestFinchRequest do
    use HTTPClient, adapter: :finch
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
      options = [params: %{a: 1, b: 2}, basic_auth: {"username", "password"}]

      assert {:ok, %Response{status: 200, body: ^response_body}} =
               TestFinchRequest.post(endpoint(ambush), req_body, headers, options)
    end

    test "request/5 success response", %{ambush: ambush} do
      Ambush.expect_once(ambush, "DELETE", "/", fn conn ->
        Plug.Conn.send_resp(conn, 200, "OK")
      end)

      assert {:ok, %Response{status: 200, body: "OK"}} =
               TestFinchRequest.request(:delete, endpoint(ambush), "", [], [])
    end
  end

  test "an error has the reason of the adapter and its kind", %{ambush: ambush} do
    Ambush.down(ambush)

    for client <- [TestDefaultRequest, TestFinchRequest] do
      assert {:error, %Error{reason: :econnrefused, kind: :econnrefused}} =
               client.get(endpoint(ambush), [], [])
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
      options = [params: %{a: 1, b: 2}, basic_auth: {"username", "password"}]

      assert {:ok, %{status: 200}} = TestDefaultRequest.get(endpoint(ambush), headers, options)

      assert_received {:telemetry, :start, measurements, meta}
      assert is_integer(measurements.system_time)
      assert meta.adapter == HTTPClient.Adapters.HTTPoison
      assert meta.method == :get
      assert meta.args == [endpoint(ambush), headers, options]

      assert_received {:telemetry, :stop, measurements, meta}
      assert is_integer(measurements.duration)
      assert meta.adapter == HTTPClient.Adapters.HTTPoison
      assert meta.method == :get
      assert meta.status_code == 200
      assert meta.args == [endpoint(ambush), headers, options]
    end
  end

  describe "an option of the steps" do
    test "raises in a module with the legacy pipeline", %{ambush: ambush} do
      url = endpoint(ambush)

      for module <- [TestFinchRequest, TestDefaultRequest], option <- [retry: false, raw: true] do
        assert_raise ArgumentError, ~r/needs the steps pipeline.*pipeline: :steps/s, fn ->
          module.post(url, "{}", [], [option])
        end
      end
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

  defp endpoint(%{port: port}, path \\ "/"), do: "http://localhost:#{port}#{path}"
end
