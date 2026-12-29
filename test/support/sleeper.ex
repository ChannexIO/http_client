defmodule HTTPClientTest.Sleeper do
  @moduledoc """
  Takes the place of `Process.sleep/1` before a repeat. It does not wait, and sends
  `{:slept, milliseconds}` to the process of the request.
  """

  def sleep(milliseconds) do
    send(self(), {:slept, milliseconds})
    :ok
  end

  @doc "Returns the delays of the calling process, from the first one, and removes them."
  def delays do
    receive do
      {:slept, milliseconds} -> [milliseconds | delays()]
    after
      0 -> []
    end
  end
end
