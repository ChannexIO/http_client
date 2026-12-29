defmodule HTTPClientTest.TelemetryForwarder do
  @moduledoc """
  Sends the events of the test process to that process as
  `{:telemetry, name, measurements, metadata}`.
  """

  @events [
    [:http_client, :request, :start],
    [:http_client, :request, :stop],
    [:http_client, :request, :exception],
    [:http_client, :retry_budget, :exhausted]
  ]

  @doc """
  Attaches the handler until the end of the test.
  """
  def attach do
    id = make_ref()
    :ok = :telemetry.attach_many(id, @events, &__MODULE__.handle_event/4, self())
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
  end

  # A handler runs in the process of the request, so the check drops the events of other tests.
  @doc false
  def handle_event([_, _, name], measurements, metadata, pid) do
    if self() == pid, do: send(pid, {:telemetry, name, measurements, metadata})
  end
end
