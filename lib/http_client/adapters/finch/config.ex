defmodule HTTPClient.Adapters.Finch.Config do
  @moduledoc """
  Provide Application.children for Application supervisor
  """

  @doc """
  Returns list of childrens for Application supervisor
  """
  def children do
    case Application.get_env(:http_client, :proxy, nil) do
      nil -> [{Finch, name: FinchHTTPClient}]
      proxies -> generate_finch_proxies(proxies)
    end
  end

  @default_max_proxy_pools 100

  @doc """
  Returns the limit of proxy pools of the steps pipeline. See `HTTPClient.Adapters.Finch.Steps`.
  """
  def max_proxy_pools do
    Application.get_env(:http_client, :max_proxy_pools, @default_max_proxy_pools)
  end

  @doc """
  Returns the number of proxy pools of the steps pipeline that run now.
  """
  def proxy_pool_count do
    HTTPClient.FinchSupervisor
    |> DynamicSupervisor.count_children()
    |> Map.fetch!(:active)
  end

  @doc """
  Returns the proxy as Mint expects it. The port can be text from an environment variable.
  """
  def proxy_address(proxy) do
    {proxy.scheme, proxy.address, to_integer(proxy.port), proxy.opts}
  end

  defp to_integer(term) when is_integer(term), do: term
  defp to_integer(term) when is_binary(term), do: String.to_integer(term)

  defp generate_finch_proxies(proxy) when is_map(proxy) do
    [
      {
        Finch,
        name: FinchHTTPClientWithProxy_0,
        pools: %{
          default: [conn_opts: [proxy: proxy_address(proxy)]]
        }
      }
    ]
  end

  defp generate_finch_proxies(proxies) when is_list(proxies) do
    proxies
    |> Enum.with_index()
    |> Enum.map(fn {proxy, index} ->
      Supervisor.child_spec(
        {
          Finch,
          name: :"FinchHTTPClientWithProxy_#{index}",
          pools: %{
            default: [conn_opts: [proxy: proxy_address(proxy)]]
          }
        },
        id: :"FinchHTTPClientWithProxy_#{index}"
      )
    end)
  end
end
