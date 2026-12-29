defmodule HTTPClient.Telemetry do
  @moduledoc """
  Telemetry integration.

  Unless specified, all time's are in `:native` units.

  HTTPClient executes the following events:

  * `[:http_client, :request, :start]` - Executed before sending a request.

    #### Measurements:
    * `:system_time` - The system time

    #### Metadata:
    * `:adapter` - The name of adapter impelementation.
    * `:args` - The arguments passed in the request (url, headers, etc.).
      With `pipeline: :steps`, `:url` and `:headers` replace it.
    * `:method` - The method used in the request.

  * `[:http_client, :request, :stop]` - Executed after a request is finished.

    #### Measurements:
    * `:duration` - Duration to make the request.

    #### Metadata:
    * `:adapter` - The name of adapter impelementation.
    * `:args` - The arguments passed in the request (url, headers, etc.).
      With `pipeline: :steps`, `:url` and the response `:headers` replace it.
    * `:method` - The method used in the request.
    * `:status_code` - This value is optional. The response status code.
    * `:error` - This value is optional. It includes any errors that occured while making the request.

  With `pipeline: :steps`, the values of the headers with credentials are `"[redacted]"`,
  and the `:url` has no user part. See `HTTPClient.Steps`. The pipeline has two more events:

  * `[:http_client, :request, :exception]` - Executed when an attempt raises, for example
    from the `:into` function. It replaces the stop event of that attempt.

    #### Measurements:
    * `:duration` - Duration to the raise.

    #### Metadata:
    * `:adapter`, `:method`, `:url` - As in the start event.
    * `:kind`, `:reason`, `:stacktrace` - The raise, as `:telemetry.span/3` gives it.

  * `[:http_client, :retry_budget, :exhausted]` - Executed when a request must repeat and
    the retry budget of the host is empty, so the caller gets the failure with no repeat.
    The budget is off by default. See `HTTPClient.RetryBudget`.

    #### Measurements:
    * `:system_time` - The system time

    #### Metadata:
    * `:adapter`, `:method`, `:url` - As in the start event.
  """

  @doc false
  # emits a `start` telemetry event and returns the the start time
  def start(event, meta \\ %{}, extra_measurements \\ %{}) do
    start_time = System.monotonic_time()
    measurements = Map.merge(extra_measurements, %{system_time: System.system_time()})
    event([event, :start], measurements, meta)
    start_time
  end

  @doc false
  # Emits a stop event.
  def stop(event, start_time, meta \\ %{}, extra_measurements \\ %{}) do
    end_time = System.monotonic_time()
    measurements = Map.merge(extra_measurements, %{duration: end_time - start_time})
    event([event, :stop], measurements, meta)
  end

  @doc false
  # Emits an exception event, with the metadata that `:telemetry.span/3` gives.
  def exception(event, start_time, kind, reason, stacktrace, meta \\ %{}) do
    measurements = %{duration: System.monotonic_time() - start_time}
    meta = Map.merge(meta, %{kind: kind, reason: reason, stacktrace: stacktrace})
    event([event, :exception], measurements, meta)
  end

  @doc false
  # Used for reporting generic events
  def event(event, measurements, meta) do
    :telemetry.execute([:http_client | event], measurements, meta)
  end
end
