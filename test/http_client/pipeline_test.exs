defmodule HTTPClientTest.PipelineTest do
  # The telemetry handlers are global, so the requests of other tests must not run in parallel.
  use ExUnit.Case, async: false

  import HTTPClientTest.LogAssertions

  alias HTTPClient.Adapters.Finch.Config
  alias HTTPClient.Error
  alias HTTPClient.Request
  alias HTTPClient.Response
  alias HTTPClient.Steps
  alias HTTPClientTest.TelemetryForwarder

  defmodule Client do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  setup do
    ambush = Ambush.open()
    {:ok, ambush: ambush, url: "http://localhost:#{ambush.port}/"}
  end

  test "a retry sends the same query", %{ambush: ambush, url: url} do
    Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 503, ""))

    assert_log("1 attempt left", fn ->
      Client.get(url <> "?b=2", [], params: [a: 1], retry: [delay: 1])
    end)

    assert Enum.map(Ambush.requests(ambush), & &1.query) == ["b=2&a=1", "b=2&a=1", "b=2&a=1"]
  end

  test "each attempt gives one start and one stop event", %{ambush: ambush, url: url} do
    TelemetryForwarder.attach()
    Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 503, ""))

    assert_log("got response with status 503", fn ->
      Client.get(url, [], retry: [delay: 1])
    end)

    assert events() == [:start, :stop, :start, :stop, :start, :stop]

    Ambush.down(ambush)

    assert_log("connection refused", fn ->
      Client.get(url, [], retry: [delay: 1, max_retries: 1])
    end)

    assert events() == [:start, :stop, :start, :stop]
  end

  describe "a body that does not decode" do
    test "gives an error for a 2xx, with no repeat", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "POST", "/", &send_json(&1, 200, "<html>"))

      assert {:error, %Error{kind: :decode, response: response}} =
               Client.post(url, "{}", [], retry: :always)

      assert %Response{status: 200, body: "<html>"} = response
      assert length(Ambush.requests(ambush)) == 1
    end

    test "decodes each +json type", %{ambush: ambush, url: url} do
      for type <- ["application/vnd.api+json", "application/problem+json; charset=utf-8"] do
        Ambush.expect(ambush, "GET", "/", fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", type)
          |> Plug.Conn.send_resp(200, ~s({"a":1}))
        end)

        assert {:ok, %Response{body: %{"a" => 1}}} = Client.get(url, [], [])
      end
    end

    test "stays raw for an error status", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "POST", "/", &send_json(&1, 502, "<html>"))

      assert {:ok, %Response{status: 502, body: "<html>"}} = Client.post(url, "{}", [], [])
    end

    test "covers a bad and an unknown content encoding", %{ambush: ambush, url: url} do
      for encoding <- ["gzip", "br"] do
        Ambush.expect(ambush, "GET", "/", fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", encoding)
          |> Plug.Conn.send_resp(200, "not compressed")
        end)

        assert {:error, %Error{kind: :decode}} = Client.get(url, [], [])
      end
    end
  end

  describe "a compressed body" do
    test "gives the plain body, and drops the two old headers", %{ambush: ambush, url: url} do
      for {encoding, body} <- [
            {"gzip", :zlib.gzip("plain")},
            {"deflate", :zlib.compress("plain")},
            {"deflate", :zlib.zip("plain")}
          ] do
        Ambush.expect(ambush, "GET", "/", &send_encoded(&1, encoding, body))

        assert {:ok, %Response{body: "plain", headers: headers}} = Client.get(url, [], [])
        refute List.keymember?(headers, "content-encoding", 0)
        refute List.keymember?(headers, "content-length", 0)
      end
    end

    if Code.ensure_loaded?(:zstd) do
      test "can be zstd, when the caller asks for it", %{ambush: ambush, url: url} do
        body = "plain" |> :zstd.compress() |> IO.iodata_to_binary()
        Ambush.expect(ambush, "GET", "/", &send_encoded(&1, "zstd", body))
        headers = [{"accept-encoding", "zstd, gzip"}]

        assert {:ok, %Response{body: "plain"}} = Client.get(url, headers, [])
        assert [%{headers: sent}] = Ambush.requests(ambush)
        assert List.keyfind(sent, "accept-encoding", 0) == {"accept-encoding", "zstd, gzip"}
      end
    end

    test "can be empty", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &send_encoded(&1, "gzip", ""))
      assert {:ok, %Response{status: 200, body: ""}} = Client.get(url, [], [])
    end

    test "stays as it is with raw: true", %{ambush: ambush, url: url} do
      body = :zlib.gzip("plain")
      Ambush.expect(ambush, "GET", "/", &send_encoded(&1, "gzip", body))

      assert {:ok, %Response{body: ^body, headers: headers}} = Client.get(url, [], raw: true)
      assert List.keymember?(headers, "content-encoding", 0)
    end
  end

  test "inspect of a request hides the credentials and the body" do
    options = [
      headers: [{"authorization", "secret1"}],
      body: {:form, [password: "secret3"]},
      options: [auth: {:bearer, "secret2"}]
    ]

    url = "http://user:secret4@host/path"
    request = Request.build(HTTPClient.Adapters.Finch, :post, url, options)

    refute inspect(request) =~ "secret"
    assert inspect(request) == ~s(#HTTPClient.Request<method: :post, url: "http://host/path">)
  end

  describe "telemetry" do
    test "hides the credentials", %{ambush: ambush, url: url} do
      TelemetryForwarder.attach()

      Ambush.expect(ambush, "GET", "/", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("set-cookie", "session=secret5")
        |> Plug.Conn.send_resp(200, "")
      end)

      headers = [{"X-Api-Key", "secret1"}, {"x-partner", "secret2"}, {"x-trace", "1"}]
      url = String.replace(url, "http://", "http://user:secret3@")
      Client.get(url, headers, auth: {:bearer, "secret4"}, sensitive_headers: ["X-Partner"])

      assert_received {:telemetry, :start, _measurements, start}
      assert_received {:telemetry, :stop, _measurements, stop}
      refute inspect({start, stop}) =~ "secret"
      assert {"x-trace", "1"} in start.headers
      assert {"x-api-key", "[redacted]"} in start.headers
      assert {"set-cookie", "[redacted]"} in stop.headers
    end

    test "gives an exception event when the :into function raises", %{ambush: ambush, url: url} do
      TelemetryForwarder.attach()
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, "data"))

      assert_raise RuntimeError, "from the caller", fn ->
        Client.get(url, [], into: {nil, fn _, _ -> raise "from the caller" end})
      end

      assert_received {:telemetry, :exception, %{duration: _}, metadata}
      assert %{kind: :error, reason: %RuntimeError{}, stacktrace: [_ | _], url: ^url} = metadata
      assert events() == [:start]
    end
  end

  test "a NaiveDateTime header value goes out as an HTTP date", %{ambush: ambush, url: url} do
    Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, ""))
    since = NaiveDateTime.add(NaiveDateTime.utc_now(), -1, :day)

    assert {:ok, %Response{status: 200}} = Client.get(url, [{"if-modified-since", since}], [])

    assert [%{headers: headers}] = Ambush.requests(ambush)
    expected = Calendar.strftime(since, "%a, %d %b %Y %H:%M:%S GMT")
    assert List.keyfind(headers, "if-modified-since", 0) == {"if-modified-since", expected}
  end

  describe "option names" do
    test "a name near a step option raises", %{url: url} do
      for {wrong, right} <- [follow_redirect: :follow_redirects, max_redirect: :max_redirects] do
        assert_raise ArgumentError, ~r/unknown option :#{wrong}, did you mean :#{right}\?/, fn ->
          Client.get(url, [], [{wrong, false}])
        end
      end
    end

    test "a wrong value raises", %{url: url} do
      for options <- [[follow_redirects: :no], [private_addresses: 1], [sensitive_headers: :a]] do
        assert_raise ArgumentError, ~r/invalid value for :\w+ option/, fn ->
          Client.get(url, [], options)
        end
      end
    end

    test "an adapter option and a nil value pass", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, ""))
      options = [receive_timeout: 1_000, hackney: [], deadline: nil, max_body: nil, into: nil]

      assert {:ok, %Response{status: 200}} = Client.get(url, [], options)
    end
  end

  describe "the :private_addresses option" do
    test "false refuses a request to a private address, with no repeat", %{
      ambush: ambush,
      url: url
    } do
      assert {:error, %Error{kind: :private_address, reason: reason}} =
               Client.get(url, [], private_addresses: false, retry: :always)

      assert reason =~ "localhost"
      assert Ambush.requests(ambush) == []
    end

    test "false covers each private range, and lets a public address through" do
      private =
        ~w(127.0.0.1 10.1.2.3 172.16.0.1 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0) ++
          ~w([::1] [fd00::1] [fe80::1] [::ffff:10.0.0.1])

      for host <- private do
        assert {_request, %Error{kind: :private_address}} = check_address("http://#{host}/")
      end

      for host <- ~w(93.184.216.34 172.32.0.1 [2606:4700::1111] [::ffff:93.184.216.34]) do
        assert {_request, :sent} = check_address("http://#{host}/")
      end
    end

    test "the default sends the request", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, ""))
      assert {:ok, %Response{status: 200}} = Client.get(url, [], [])
    end
  end

  describe "redirects" do
    test "a 302 after a PUT or a HEAD keeps the method", %{ambush: ambush, url: url} do
      for {method, name} <- [put: "PUT", head: "HEAD"] do
        Ambush.expect(ambush, name, "/", &redirect(&1, 302, "/next"))
        Ambush.expect(ambush, name, "/next", &Plug.Conn.send_resp(&1, 200, ""))

        assert_log("redirecting to /next", fn ->
          assert {:ok, %Response{status: 200}} = Client.request(method, url, "", [], [])
        end)
      end
    end

    test "a 303 after a PUT changes to GET", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "PUT", "/", &redirect(&1, 303, "/next"))
      Ambush.expect(ambush, "GET", "/next", &Plug.Conn.send_resp(&1, 200, "ok"))

      assert_log("redirecting to /next", fn ->
        assert {:ok, %Response{body: "ok"}} = Client.put(url, "data", [], [])
      end)
    end

    test "another host gets no credentials", %{ambush: ambush, url: url} do
      other = Ambush.open()
      Ambush.expect(ambush, "GET", "/", &redirect(&1, 302, "http://u:p@localhost:#{other.port}/"))
      Ambush.expect(other, "GET", "/", &Plug.Conn.send_resp(&1, 200, "ok"))

      headers = [
        {"Cookie", "session=1"},
        {"Authorization", "secret"},
        {"X-Api-Key", "secret"},
        {"x-partner", "secret"},
        {"x-trace", "1"}
      ]

      response =
        refute_log("u:p@", fn ->
          assert_log("redirecting to http://localhost:#{other.port}/", fn ->
            assert {:ok, response} = Client.get(url, headers, sensitive_headers: ["X-Partner"])
            response
          end)
        end)

      assert response.body == "ok"
      assert response.request_url.userinfo == nil

      names = other |> Ambush.requests() |> hd() |> Map.get(:headers) |> Enum.map(&elem(&1, 0))
      assert "x-trace" in names
      refute "cookie" in names
      refute "authorization" in names
      refute "x-api-key" in names
      refute "x-partner" in names
    end

    test "from HTTPS to HTTP needs location_trusted" do
      next = fn
        %{url: %{scheme: "https"}} = request -> {request, redirect_response("http://host/plain")}
        request -> {request, %Response{status: 200}}
      end

      assert_log("no redirect from HTTPS to HTTP: http://host/plain", fn ->
        request = Request.build(HTTPClient.Adapters.Finch, :get, "https://host/")
        assert {_request, %Response{status: 302}} = Steps.follow_redirects(request, next)
      end)

      assert_log("redirecting to http://host/plain", fn ->
        options = [options: [location_trusted: true]]
        request = Request.build(HTTPClient.Adapters.Finch, :get, "https://host/", options)
        assert {_request, %Response{status: 200}} = Steps.follow_redirects(request, next)
      end)
    end

    test "a 302 after a POST drops the body and its headers", %{ambush: ambush, url: url} do
      test = self()
      Ambush.expect(ambush, "POST", "/", &redirect(&1, 302, "/next"))

      Ambush.expect(ambush, "GET", "/next", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {body, Plug.Conn.get_req_header(conn, "content-type")})
        Plug.Conn.send_resp(conn, 200, "ok")
      end)

      headers = [{"Content-Type", "application/json"}]

      assert_log("redirecting to /next", fn ->
        assert {:ok, %Response{body: "ok"}} = Client.post(url, ~s({"secret":1}), headers, [])
      end)

      assert_received {"", []}
    end

    test "a 307 keeps the method and the body", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "POST", "/", &redirect(&1, 307, "/next"))
      Ambush.expect(ambush, "POST", "/next", &Plug.Conn.send_resp(&1, 200, "ok"))

      assert_log("redirecting to /next", fn ->
        assert {:ok, %Response{body: "ok"}} = Client.post(url, "data", [], [])
      end)

      assert Enum.map(Ambush.requests(ambush), & &1.body) == ["data", "data"]
    end

    test "too many redirects give an error", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &redirect(&1, 302, "/"))

      assert_log("redirecting to /", fn ->
        assert {:error, %Error{kind: :too_many_redirects, response: %Response{status: 302}}} =
                 Client.get(url, [], max_redirects: 2)
      end)
    end

    test "a redirect with no location returns the response", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 302, ""))

      assert {:ok, %Response{status: 302}} = Client.get(url, [], [])
    end
  end

  describe "errors" do
    test "tell a timeout of the connection from a timeout of the answer" do
      connect = %Finch.TransportError{reason: :timeout, phase: :connect}
      answer = %Finch.TransportError{reason: :timeout}

      assert %Error{reason: "timeout", kind: :connect_timeout} = Error.wrap(connect)
      assert %Error{reason: "timeout", kind: :timeout} = Error.wrap(answer)
    end

    test "keep the text reason and add the kind", %{ambush: ambush, url: url} do
      Ambush.down(ambush)

      assert {:error, %Error{reason: "connection refused", kind: :econnrefused}} =
               Client.get(url, [], retry: false)
    end

    test "cover a full connection pool", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", fn conn ->
        Process.sleep(500)
        Plug.Conn.send_resp(conn, 200, "")
      end)

      kinds =
        1..60
        |> Task.async_stream(fn _ -> Client.get(url, [], timeout: 20, retry: false) end,
          max_concurrency: 60
        )
        |> Enum.frequencies_by(fn {:ok, {_, result}} -> Map.get(result, :kind, :sent) end)

      assert %{sent: 50, pool_timeout: 10} == kinds
    end

    test "encode to JSON as before" do
      assert Jason.encode!(%Error{reason: :timeout, kind: :timeout}) == ~s({"reason":"timeout"})
    end

    test "raise from an atom, a text or a keyword list" do
      assert_raise Error, "timeout", fn -> raise Error, :timeout end
      assert_raise Error, "lost", fn -> raise Error, "lost" end

      assert %Error{reason: "lost", kind: :closed} =
               Error.exception(reason: "lost", kind: :closed)
    end

    test "know when the server did not get the request" do
      connect = %Finch.TransportError{reason: :timeout, phase: :connect}

      for error <- [connect, %HTTPoison.Error{reason: :econnrefused}, %Error{kind: :pool_timeout}] do
        assert Error.not_sent?(error)
      end

      for error <- [
            %Finch.TransportError{reason: :timeout},
            %Mint.TransportError{reason: :closed}
          ] do
        refute Error.not_sent?(error)
      end
    end
  end

  describe "the :logger_context option" do
    test "logs each failed attempt with the label and the proxy", %{ambush: ambush} do
      Ambush.down(ambush)
      opts = [proxy_headers: [{"proxy-authorization", "Basic secret"}]]
      proxy = %{scheme: :http, address: "localhost", port: ambush.port, opts: opts}
      options = [logger_context: "auth", proxy: proxy, retry: [delay: 1, max_retries: 1]]

      line = "http_client auth, proxy: http://localhost:#{ambush.port}. connection refused"

      refute_log("secret", fn ->
        assert_log(~r/#{Regex.escape(line)}.*#{Regex.escape(line)}/s, fn ->
          Client.get("http://example.invalid/", [], options)
        end)
      end)
    end

    test "logs nothing for a response, or without the option", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 500, ""))
      options = [logger_context: "auth", retry: false]
      refute_log(~r/./, fn -> Client.get(url, [], options) end)

      Ambush.down(ambush)
      refute_log(~r/./, fn -> Client.get(url, [], retry: false) end)
    end
  end

  test "a wrong :retry option raises before the request", %{url: url} do
    assert_raise ArgumentError, ~r/invalid :retry option/, fn ->
      Client.get(url, [], retry: :sometimes)
    end
  end

  describe "the :proxy option" do
    test "sends the request through the proxy and names it", %{ambush: ambush} do
      Ambush.expect(ambush, "GET", "/path", &Plug.Conn.send_resp(&1, 200, "via proxy"))
      proxy = %{scheme: :http, address: "localhost", port: "#{ambush.port}", opts: []}

      assert {:ok, %Response{body: "via proxy"} = response} =
               Client.get("http://example.invalid/path", [], proxy: [proxy])

      assert Response.get_private(response, :proxy) == "http://localhost:#{ambush.port}"
    end

    test "a new proxy over the limit of pools gives an error", %{ambush: ambush} do
      Ambush.expect(ambush, "GET", "/path", &Plug.Conn.send_resp(&1, 200, "via proxy"))
      known = %{scheme: :http, address: "localhost", port: ambush.port, opts: []}
      new = %{known | opts: [proxy_headers: [{"x-session", "new"}]]}
      url = "http://example.invalid/path"
      assert {:ok, %Response{body: "via proxy"}} = Client.get(url, [], proxy: known)

      pools = Config.proxy_pool_count()
      Application.put_env(:http_client, :max_proxy_pools, pools)
      on_exit(fn -> Application.delete_env(:http_client, :max_proxy_pools) end)
      assert Config.max_proxy_pools() == pools

      refute_log("retry", fn ->
        assert {:error, %Error{kind: :pool_limit}} = Client.get(url, [], proxy: new)
      end)

      assert {:ok, %Response{body: "via proxy"}} = Client.get(url, [], proxy: known)
      assert Config.proxy_pool_count() == pools
    end

    test "nil gives a direct connection", %{ambush: ambush, url: url} do
      Ambush.expect(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 200, "direct"))

      assert {:ok, response} = Client.get(url, [], proxy: nil, tls_versions: [:"tlsv1.2"])
      assert response.body == "direct"
      assert Response.get_private(response, :proxy) == nil
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, body)
  end

  defp send_encoded(conn, encoding, body) do
    conn
    |> Plug.Conn.put_resp_header("content-encoding", encoding)
    |> Plug.Conn.send_resp(200, body)
  end

  defp redirect(conn, status, location) do
    conn
    |> Plug.Conn.put_resp_header("location", location)
    |> Plug.Conn.send_resp(status, "")
  end

  defp redirect_response(location), do: %Response{status: 302, headers: [{"location", location}]}

  defp check_address(url) do
    options = [options: [private_addresses: false]]
    request = Request.build(HTTPClient.Adapters.Finch, :get, url, options)
    Steps.check_address(request, &{&1, :sent})
  end

  defp events do
    receive do
      {:telemetry, name, _measurements, _metadata} -> [name | events()]
    after
      0 -> []
    end
  end
end
