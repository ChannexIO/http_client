defmodule HTTPClient.Retry do
  @default_delay :timer.seconds(2)
  @default_max_cap :timer.minutes(20)
  @default_max_retries 2
  @default_max_retries_growing 5
  @max_jitter 0.1
  @max_jitter_exponent 0.5

  @schema [
    condition_step: [
      type: :any,
      doc: """
      `:transient` to repeat on 408, 429 and 5xx, or a step that gets `{request, response}` \
      and returns `true`, `false` or `:transient`. The default repeats each 5xx. \
      An exception does not call it.\
      """
    ],
    exceptions: [
      type: {:in, [:always, :safe]},
      default: :always,
      doc: """
      `:always` repeats each method after each exception. `:safe` repeats after an \
      exception only if the repeat is safe (see above).\
      """
    ],
    delay: [
      type: {:or, [:non_neg_integer, {:in, [:exponent, :x_rate_limit]}]},
      default: @default_delay,
      doc: """
      Milliseconds before the next attempt, `:exponent` (1, 2, 4... seconds), or \
      `:x_rate_limit` (until the time in the `x-ratelimit-reset` header, which is a \
      Unix time or a number of seconds). A `retry-after` header on a 429 or a 503 \
      replaces it.\
      """
    ],
    max_retries: [
      type: :non_neg_integer,
      doc: """
      The repeats after the first request, for each delay mode. The default is \
      `#{@default_max_retries}` for a fixed delay, and \
      `#{@default_max_retries_growing}` for `:exponent` and `:x_rate_limit`.\
      """
    ],
    max_cap: [
      type: :non_neg_integer,
      default: @default_max_cap,
      doc: """
      The longest delay in milliseconds, for all modes but the fixed delay. It cuts the \
      `:exponent` delay. If the server asks for a longer delay, the retry stops and the \
      caller gets the response, because an earlier repeat breaks the limit of the server.\
      """
    ]
  ]

  @schema_wrapped NimbleOptions.new!(@schema)

  @moduledoc """
  The rules of the retry step: repeat or stop, and the delay before the next attempt.

  `decide/4` sends nothing and does not sleep. `HTTPClient.Steps.retry/2` runs its decision.

  ## The `:retry` option

  | Value           | Response                         | Exception              |
  | --------------- | -------------------------------- | ---------------------- |
  | not set, `nil`  | GET/HEAD on 408, 429, 5xx        | every method           |
  | `:safe`         | GET/HEAD on 408, 429, 5xx        | a safe repeat          |
  | `:always`       | every method on 408, 429, 5xx    | every method           |
  | `false`         | never                            | never                  |
  | a keyword list  | `:condition_step`                | see `:exceptions`      |

  ## A request that must not go two times

  An exception can come after the server took the request, so the repeat can do a write
  two times. That is correct for a request that sets a value, for example a price update.
  A request that adds something, for example a message or a payment, must use
  `retry: :safe`, `retry: [exceptions: :safe]` or `retry: false`.

  A repeat is safe if it cannot send a write two times:

    * the method is GET or HEAD
    * the request has an `idempotency-key` header
    * the server did not get the request: the error is from the connect phase, the proxy
      tunnel or the connection pool

  With the safe rule, a POST repeats after `:econnrefused`, and not after `:timeout` or
  `:closed`.

  ## Keyword list

  #{NimbleOptions.docs(@schema_wrapped)}
  """

  alias HTTPClient.Error
  alias HTTPClient.Request
  alias HTTPClient.Response

  # A response repeats by the same rule with no `:retry` option and with `retry: :safe`.
  defguardp is_unset_or_safe(retry) when retry in [nil, :safe]

  @type decision() ::
          :stop
          | {:retry,
             %{
               delay: non_neg_integer(),
               type: :fixed | :exponent | :x_rate_limit | :retry_after,
               attempts_left: pos_integer()
             }}

  @doc """
  Checks the `:retry` option. Raises `ArgumentError` on a wrong value.
  """
  def validate!(retry) when retry in [nil, false, :safe, :always], do: retry

  def validate!(retry) do
    with true <- Keyword.keyword?(retry),
         {:ok, _valid} <- NimbleOptions.validate(retry, @schema_wrapped) do
      retry
    else
      false ->
        raise ArgumentError,
              "invalid :retry option: expected :safe, :always, false or a keyword list, " <>
                "got: #{inspect(retry)}"

      {:error, %NimbleOptions.ValidationError{} = error} ->
        raise ArgumentError, "invalid :retry option: #{Exception.message(error)}"
    end
  end

  @doc """
  Decides what follows the outcome of attempt number `retry_count` (from 0).
  """
  @spec decide(Request.t(), Response.t() | Exception.t(), non_neg_integer(), DateTime.t()) ::
          decision()
  def decide(request, outcome, retry_count, now) do
    retry = Map.get(request.options, :retry)
    options = options(retry)
    attempts_left = max_retries(options) - retry_count

    with true <- attempts_left > 0 and repeat?(retry, request, outcome),
         {type, delay} <- delay(options, outcome, retry_count, now) do
      {:retry, %{type: type, delay: delay, attempts_left: attempts_left}}
    else
      _stop -> :stop
    end
  end

  @doc """
  Spreads the delay, so that many clients do not repeat at the same moment.

  An `:exponent` delay becomes shorter by up to 50%. Each other delay becomes longer by up
  to 10%: the server refuses a request before its own delay, and a fixed delay is a minimum.
  """
  def jitter(%{type: :exponent, delay: delay} = params) do
    %{params | delay: shorten(delay)}
  end

  def jitter(%{delay: delay} = params) do
    %{params | delay: lengthen(delay)}
  end

  defp shorten(delay), do: round(delay * (1 - random_share(@max_jitter_exponent)))
  defp lengthen(delay), do: round(delay * (1 + random_share(@max_jitter)))

  defp random_share(max_share), do: max_share * :rand.uniform()

  defp options(retry) when is_list(retry), do: retry
  defp options(_retry), do: []

  defp run_condition({module, function, args}, state), do: apply(module, function, [state | args])
  defp run_condition({module, options}, state), do: module.run(state, options)
  defp run_condition(module, state) when is_atom(module), do: module.run(state, [])
  defp run_condition(fun, state) when is_function(fun, 1), do: fun.(state)

  defp repeat?(false, _request, _outcome), do: false
  defp repeat?(:always, _request, outcome), do: transient?(outcome)

  defp repeat?(nil, _request, exception) when is_exception(exception), do: true

  defp repeat?(:safe, request, exception) when is_exception(exception) do
    safe_repeat?(request, exception)
  end

  defp repeat?(retry, request, response) when is_unset_or_safe(retry) do
    request.method in [:get, :head] and transient?(response)
  end

  defp repeat?(options, request, exception) when is_exception(exception) do
    options[:exceptions] != :safe or safe_repeat?(request, exception)
  end

  defp repeat?(options, request, response) do
    case Keyword.get(options, :condition_step) do
      nil -> response.status >= 500
      :transient -> transient?(response)
      step -> condition_met?(step, request, response)
    end
  end

  defp condition_met?(step, request, response) do
    case run_condition(step, {request, response}) do
      :transient -> transient?(response)
      result -> result
    end
  end

  defp transient?(%Response{status: status}), do: status in [408, 429] or status in 500..599
  defp transient?(_exception), do: true

  defp safe_repeat?(request, exception) do
    request.method in [:get, :head] or Error.not_sent?(exception) or
      List.keymember?(request.headers, "idempotency-key", 0)
  end

  defp max_retries(options) do
    Keyword.get_lazy(options, :max_retries, fn -> default_max_retries(options[:delay]) end)
  end

  defp default_max_retries(delay) when is_atom(delay) and not is_nil(delay) do
    @default_max_retries_growing
  end

  defp default_max_retries(_delay), do: @default_max_retries

  # The server picks the delay with `retry-after`, the caller still owns the limits.
  defp delay(options, outcome, retry_count, now) do
    case retry_after(outcome, now) do
      nil -> configured_delay(options, outcome, retry_count, now)
      delay -> server_delay(:retry_after, delay, options)
    end
  end

  defp configured_delay(options, outcome, retry_count, now) do
    case Keyword.get(options, :delay, @default_delay) do
      :exponent -> {:exponent, capped_exponent(retry_count, options)}
      :x_rate_limit -> server_delay(:x_rate_limit, x_rate_limit(outcome, now), options)
      delay -> {:fixed, delay}
    end
  end

  defp capped_exponent(retry_count, options) do
    seconds = Integer.pow(2, retry_count)
    min(seconds * 1_000, max_cap(options))
  end

  # A repeat before the time of the server only gets a new refusal, so the retry stops.
  defp server_delay(type, delay, options) do
    if delay <= max_cap(options), do: {type, delay}, else: :stop
  end

  defp max_cap(options), do: Keyword.get(options, :max_cap, @default_max_cap)

  defp retry_after(%Response{status: status} = response, now) when status in [429, 503] do
    case header(response, "retry-after") do
      nil -> nil
      value -> parse_retry_after(value, now)
    end
  end

  defp retry_after(_outcome, _now), do: nil

  defp parse_retry_after(value, now) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 -> :timer.seconds(seconds)
      _not_seconds -> until_http_date(value, now)
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @http_date ~r/^\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT$/

  defp until_http_date(value, now) do
    case parse_http_date(value) do
      {:ok, datetime} -> milliseconds_until(datetime, now)
      :error -> nil
    end
  end

  defp parse_http_date(value) do
    with [_match, day, month, year, time] <- Regex.run(@http_date, value),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         month = String.pad_leading("#{index + 1}", 2, "0"),
         {:ok, datetime, 0} <- DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z") do
      {:ok, datetime}
    else
      _not_a_date -> :error
    end
  end

  defp milliseconds_until(datetime, now) do
    datetime
    |> DateTime.diff(now, :millisecond)
    |> max(0)
  end

  defp x_rate_limit(%Response{} = response, now) do
    with remaining when remaining in [nil, "", "0"] <- header(response, "x-ratelimit-remaining"),
         reset when is_binary(reset) <- header(response, "x-ratelimit-reset"),
         {value, ""} <- Integer.parse(reset),
         seconds when seconds > 0 <- seconds_until_reset(value, now) do
      :timer.seconds(seconds)
    else
      _no_reset_time -> @default_delay
    end
  end

  defp x_rate_limit(_exception, _now), do: @default_delay

  # Some servers send the Unix time of the reset, others the seconds until it. A value after
  # yesterday is a Unix time: the reset can be a little in the past when the clocks differ.
  defp seconds_until_reset(value, now) do
    yesterday = DateTime.add(now, -1, :day)

    if value > DateTime.to_unix(yesterday) do
      value - DateTime.to_unix(now)
    else
      value
    end
  end

  defp header(response, name) do
    Enum.find_value(response.headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end
end
