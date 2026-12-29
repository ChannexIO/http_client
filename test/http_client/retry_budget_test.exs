defmodule HTTPClientTest.RetryBudgetTest do
  # The telemetry handlers are global, so the requests of other tests must not run in parallel.
  use ExUnit.Case, async: false

  import HTTPClientTest.LogAssertions

  alias HTTPClient.Request
  alias HTTPClient.Response
  alias HTTPClient.RetryBudget

  defmodule Client do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  @lost %Mint.TransportError{reason: :closed}

  setup do
    Application.put_env(:http_client, :retry_budget, true)
    on_exit(fn -> Application.delete_env(:http_client, :retry_budget) end)
  end

  test "the budget is off without the application config", %{test: test} do
    Application.delete_env(:http_client, :retry_budget)

    assert failures(request(test), 30) == List.duplicate(true, 30)
  end

  test "a failure repeats until half of the tokens are used", %{test: test} do
    request = request(test)

    assert failures(request, 9) == List.duplicate(true, 9)
    assert failures(request, 3) == [false, false, false]
  end

  test "a 429 does not use the budget, and successes fill it again", %{test: test} do
    request = request(test)
    failures(request, 10)

    assert RetryBudget.allow_retry?(request, %Response{status: 429})
    refute RetryBudget.allow_retry?(request, %Response{status: 503})

    for status <- [200, 404],
        _ <- 1..5,
        do: RetryBudget.allow_retry?(request, %Response{status: status})

    refute RetryBudget.allow_retry?(request, @lost)

    for _ <- 1..30, do: RetryBudget.allow_retry?(request, %Response{status: 200})
    assert RetryBudget.allow_retry?(request, @lost)
  end

  test "each host has its own budget, and a request can leave it", %{test: test} do
    request = request(test)
    failures(request, 12)

    assert RetryBudget.allow_retry?(request("#{test}-other"), @lost)
    assert RetryBudget.allow_retry?(put_in(request.options[:retry_budget], false), @lost)
  end

  test "the retry step stops the repeats to a host that is down" do
    ambush = Ambush.open()
    url = "http://localhost:#{ambush.port}/"
    Ambush.stub(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 503, ""))

    assert_log("got response with status 503", fn ->
      for _ <- 1..8 do
        assert {:ok, %Response{status: 503}} =
                 Client.get(url, [], retry: [max_retries: 1, delay: 1])
      end
    end)

    # Each of the first 5 calls repeats one time and uses 2 tokens. The other 3 do not repeat.
    assert length(Ambush.requests(ambush)) == 5 * 2 + 3
  end

  test "the retry step tells when the budget stops a repeat" do
    ambush = Ambush.open()
    url = "http://localhost:#{ambush.port}/"
    Ambush.stub(ambush, "GET", "/", &Plug.Conn.send_resp(&1, 503, ""))
    HTTPClientTest.TelemetryForwarder.attach()

    refute_log("budget", fn ->
      for _ <- 1..10, do: Client.get(url, [], retry: false)
    end)

    assert_log("the retry budget of localhost is empty", fn ->
      assert {:ok, %Response{status: 503}} = Client.get(url, [], retry: [delay: 1])
    end)

    assert_received {:telemetry, :exhausted, %{system_time: _}, %{method: :get, url: ^url}}
  end

  defp request(name) do
    Request.build(HTTPClient.Adapters.Finch, :get, "http://#{name}.test/")
  end

  defp failures(request, count) do
    for _ <- 1..count, do: RetryBudget.allow_retry?(request, @lost)
  end
end
