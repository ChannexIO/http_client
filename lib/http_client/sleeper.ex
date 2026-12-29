defmodule HTTPClient.Sleeper do
  @moduledoc false
  # The wait before a repeat. The tests of this library replace it, so that they check the
  # delay and do not wait for it.

  @sleeper Application.compile_env(:http_client, :sleeper, Process)

  def sleep(milliseconds), do: @sleeper.sleep(milliseconds)
end
