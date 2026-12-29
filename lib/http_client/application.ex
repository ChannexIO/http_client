defmodule HTTPClient.Application do
  @moduledoc false

  use Application

  def start(_type, _args) do
    HTTPClient.RetryBudget.create_table()
    Enum.each([:json_library, :zstd_library], &warn_on_missing_library/1)

    # Both pool sets start: a module selects its pipeline at compile time (`pipeline: :steps`).
    children = [
      {Finch, name: HTTPClient.Finch},
      {DynamicSupervisor,
       strategy: :one_for_one,
       name: HTTPClient.FinchSupervisor,
       max_children: HTTPClient.Adapters.Finch.Config.max_proxy_pools()}
      | HTTPClient.Adapters.Finch.Config.children()
    ]

    opts = [strategy: :one_for_one, name: HTTPClient.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # A default that is not there gives no warning: zstd is optional before Erlang/OTP 28.
  defp warn_on_missing_library(key) do
    library = Application.get_env(:http_client, key)

    if library && not Code.ensure_loaded?(library) do
      IO.warn("""
      found #{inspect(library)} in the application configuration of :http_client as \
      #{inspect(key)}, but module #{inspect(library)} is not available. \
      Make sure that it is a dependency in mix.exs.
      """)
    end
  end
end
