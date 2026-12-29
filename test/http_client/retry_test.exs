defmodule HTTPClientTest.RetryTest do
  use ExUnit.Case, async: true

  alias HTTPClient.Request
  alias HTTPClient.Response
  alias HTTPClient.Retry

  @lost %Mint.TransportError{reason: :closed}
  @refused %Finch.TransportError{reason: :econnrefused, phase: :connect}
  @pool_full %HTTPClient.Error{reason: "no free connection", kind: :pool_timeout}

  # {retry option, method, outcome, repeats?}
  @table [
    {:unset, :get, 503, true},
    {:unset, :get, 429, true},
    {:unset, :get, 404, false},
    {:unset, :get, :lost, true},
    {:unset, :post, 503, false},
    {:unset, :post, :lost, true},
    {nil, :post, :lost, true},
    {:safe, :head, :lost, true},
    {:safe, :put, 503, false},
    {:safe, :post, :lost, false},
    {:unset, :post, :refused, true},
    {:safe, :post, :refused, true},
    {:safe, :post, :pool_full, true},
    {:always, :post, 503, true},
    {:always, :post, 200, false},
    {:always, :post, 404, false},
    {:always, :post, :lost, true},
    {false, :get, 503, false},
    {false, :get, :lost, false},
    {false, :post, :refused, false},
    {[], :post, 503, true},
    {[], :post, 429, false},
    {[], :get, :lost, true},
    {[], :post, :lost, true},
    {[exceptions: :always], :post, :lost, true},
    {[exceptions: :safe], :get, :lost, true},
    {[exceptions: :safe], :post, :lost, false},
    {[exceptions: :safe], :post, :refused, true},
    {[max_retries: 0], :post, 503, false},
    {[max_retries: 0], :post, :lost, false}
  ]

  for {retry, method, outcome, repeats?} <- @table do
    test "retry: #{inspect(retry)}, #{method}, #{outcome} -> #{repeats?}" do
      decision =
        Retry.decide(
          request(unquote(method), unquote(retry)),
          outcome(unquote(outcome)),
          0,
          now()
        )

      assert match?({:retry, _}, decision) == unquote(repeats?)
    end
  end

  test "the condition_step :transient repeats the transient statuses of every method" do
    returns_transient = fn {_request, _response} -> :transient end

    for step <- [:transient, returns_transient], method <- [:get, :post] do
      request = request(method, condition_step: step)

      for status <- [408, 429, 500, 503] do
        assert {:retry, _params} = Retry.decide(request, outcome(status), 0, now())
      end

      for status <- [200, 302, 400, 404] do
        assert Retry.decide(request, outcome(status), 0, now()) == :stop
      end
    end
  end

  test "a condition_step function decides its own cases before :transient" do
    step = fn
      {_request, %{status: 503}} -> false
      {_request, %{status: 400}} -> true
      _other -> :transient
    end

    request = request(:post, condition_step: step)

    assert Retry.decide(request, outcome(503), 0, now()) == :stop
    assert {:retry, _params} = Retry.decide(request, outcome(400), 0, now())
    assert {:retry, _params} = Retry.decide(request, outcome(429), 0, now())
    assert Retry.decide(request, outcome(200), 0, now()) == :stop
  end

  test "the condition_step selects the responses to repeat" do
    request =
      request(:post, condition_step: fn {_request, response} -> response.status == 404 end)

    assert {:retry, _} = Retry.decide(request, outcome(404), 0, now())
    assert :stop = Retry.decide(request, outcome(503), 0, now())
  end

  test "each delay mode has a default limit" do
    assert retries(delay: 10) == 2
    assert retries(delay: :exponent) == 5
    assert retries(delay: :x_rate_limit) == 5
    assert retries(delay: :exponent, max_retries: 8) == 8
  end

  test "the exponential delay doubles up to max_cap" do
    request = request(:get, delay: :exponent, max_cap: 5_000)

    delays =
      for count <- 0..4 do
        {:retry, %{delay: delay}} = Retry.decide(request, outcome(503), count, now())
        delay
      end

    assert delays == [1_000, 2_000, 4_000, 5_000, 5_000]
  end

  test "an idempotency-key header makes the repeat of a POST safe" do
    request = %{request(:post, :safe) | headers: [{"idempotency-key", "abc"}]}

    assert {:retry, _params} = Retry.decide(request, @lost, 0, now())
  end

  test "Retry-After accepts seconds and a date" do
    now = now()

    assert retry_after("7", now) == 7_000
    assert retry_after("60", now) == 60_000
    assert retry_after(http_date(DateTime.add(now, 30)), now) == 30_000
    assert retry_after(http_date(DateTime.add(now, -1, :hour)), now) == 0
  end

  test "Retry-After sets the delay of a 429 and a 503 only" do
    request = request(:get, :unset)

    for status <- [429, 503] do
      response = %Response{status: status, headers: [{"retry-after", "7"}]}

      assert {:retry, %{type: :retry_after, delay: 7_000}} =
               Retry.decide(request, response, 0, now())
    end

    response = %Response{status: 500, headers: [{"retry-after", "7"}]}
    assert {:retry, %{type: :fixed}} = Retry.decide(request, response, 0, now())
  end

  test "a delay of the server over max_cap stops the retry" do
    now = now()
    in_1_day = now |> DateTime.add(1, :day) |> DateTime.to_unix() |> to_string()

    assert decide_retry_after("61", now) == :stop
    assert decide_retry_after("999999", now) == :stop
    assert decide_x_rate_limit(in_1_day, now) == :stop
  end

  test "an unreadable Retry-After falls back to the configured delay" do
    for value <- ["soon", "1.5", "-3", "Tue, 99 Foo 00:00:30 GMT"] do
      assert retry_after(value, now()) == 10
    end
  end

  test "x_rate_limit with a reset time in the past gives the default delay" do
    now = now()

    for seconds <- [1, 3_600] do
      past = now |> DateTime.add(-seconds) |> DateTime.to_unix()
      assert x_rate_limit("#{past}", now) == 2_000
    end
  end

  test "x_rate_limit waits for the reset time, as a Unix time or as seconds" do
    now = now()
    in_30_seconds = now |> DateTime.add(30) |> DateTime.to_unix() |> to_string()

    assert x_rate_limit(in_30_seconds, now) == 30_000
    assert x_rate_limit("30", now) == 30_000
  end

  test "jitter cuts an :exponent delay by up to 50%, and adds up to 10% to the others" do
    delays = for _ <- 1..200, do: Retry.jitter(%{type: :exponent, delay: 1_000}).delay

    assert Enum.all?(delays, &(&1 in 500..1_000))
    assert Enum.min(delays) < 900

    for _ <- 1..200, type <- [:retry_after, :x_rate_limit, :fixed] do
      assert Retry.jitter(%{type: type, delay: 1_000}).delay in 1_000..1_100
    end
  end

  test "validate!/1 raises on a wrong option" do
    wrong = [:sometimes, true, [max_retry: 1], [delay: :fast], [max_retries: -1]]

    for retry <- [[exceptions: :sometimes] | wrong] do
      assert_raise ArgumentError, ~r/invalid :retry option/, fn -> Retry.validate!(retry) end
    end
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  defp http_date(datetime), do: Calendar.strftime(datetime, "%a, %d %b %Y %H:%M:%S GMT")

  defp retries(options) do
    request = request(:get, options)
    Enum.find(0..100, &(Retry.decide(request, outcome(503), &1, now()) == :stop))
  end

  defp retry_after(value, now) do
    {:retry, %{delay: delay}} = decide_retry_after(value, now)
    delay
  end

  defp decide_retry_after(value, now) do
    options = [condition_step: fn _ -> true end, delay: 10, max_cap: 60_000]
    response = %Response{status: 429, headers: [{"retry-after", value}]}
    Retry.decide(request(:get, options), response, 0, now)
  end

  defp x_rate_limit(reset, now) do
    {:retry, %{delay: delay}} = decide_x_rate_limit(reset, now)
    delay
  end

  defp decide_x_rate_limit(reset, now) do
    headers = [{"x-ratelimit-remaining", "0"}, {"x-ratelimit-reset", reset}]
    request = request(:get, delay: :x_rate_limit, max_cap: 60_000)
    response = %Response{status: 500, headers: headers}
    Retry.decide(request, response, 0, now)
  end

  defp request(method, :unset), do: %Request{method: method, options: %{}}
  defp request(method, retry), do: %Request{method: method, options: %{retry: retry}}

  defp outcome(:lost), do: @lost
  defp outcome(:refused), do: @refused
  defp outcome(:pool_full), do: @pool_full
  defp outcome(status), do: %Response{status: status}
end
