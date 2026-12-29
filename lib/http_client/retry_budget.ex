defmodule HTTPClient.RetryBudget do
  @moduledoc """
  A limit for the retries to one host, so that an outage of the host does not multiply the
  load on it. The budget is off by default: see "Configuration".

  Each host (scheme, name and port) has a count of tokens on this node. A failure, which is
  an exception or a 5xx status, takes one token. Each other response gives a part of a
  token back. A failure repeats only while more than half of the tokens are there.

  With the defaults, the retries to a host stop at the 10th failure in a row, and the first
  request of each call still goes to the host. The retries start again when the host gives
  about 10 good responses for each failure. After a long outage the count is zero, and about
  100 good responses fill it to the half. A 429 or a 408 does not use the budget, because
  the host asks for that repeat.

  ## Configuration

      config :http_client, retry_budget: true
      config :http_client, retry_budget: [max_tokens: 20, token_ratio: 0.1]

  `true` uses the values of the second line. The request option `retry_budget: false`
  takes one request out of the budget.

  All requests to a host share one count. Before you turn the budget on, make sure that
  one tenant with a constant 5xx cannot use the tokens of the others.
  """

  alias HTTPClient.{Request, Response}

  @table :http_client_retry_budget
  @scale 1000
  @default_max_tokens 20
  @default_token_ratio 0.1

  @doc false
  def create_table do
    :ets.new(@table, [:named_table, :public, write_concurrency: true])
  end

  @doc """
  Counts the outcome of one attempt. Returns false if a failure must not repeat.
  """
  def allow_retry?(%Request{} = request, response_or_exception) do
    case {settings(request), outcome(response_or_exception)} do
      {nil, _outcome} -> true
      {_settings, :neutral} -> true
      {settings, :success} -> add(request, settings.ratio, settings) > 0
      {settings, :failure} -> add(request, -@scale, settings) > div(settings.max, 2)
    end
  end

  defp outcome(%Response{status: status}) when status in [408, 429], do: :neutral
  defp outcome(%Response{status: status}) when status < 500, do: :success
  defp outcome(_response_or_exception), do: :failure

  defp settings(%{options: %{retry_budget: false}}), do: nil

  defp settings(_request) do
    case Application.get_env(:http_client, :retry_budget, false) do
      off when off in [false, nil] -> nil
      true -> scaled([])
      options -> scaled(options)
    end
  end

  defp scaled(options) do
    max = Keyword.get(options, :max_tokens, @default_max_tokens)
    ratio = Keyword.get(options, :token_ratio, @default_token_ratio)
    %{max: max * @scale, ratio: round(ratio * @scale)}
  end

  # The update is atomic. The count stays between zero and the maximum.
  defp add(%{url: url}, amount, %{max: max}) do
    key = {url.scheme, url.host, url.port}
    limit = if amount < 0, do: {2, amount, 0, 0}, else: {2, amount, max, max}
    :ets.update_counter(@table, key, limit, {key, max})
  end
end
