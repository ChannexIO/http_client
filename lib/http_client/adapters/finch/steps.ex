defmodule HTTPClient.Adapters.Finch.Steps do
  @moduledoc """
  The Finch adapter of the steps pipeline (`use HTTPClient, pipeline: :steps`).

  It starts a Finch pool for each proxy on the first request through it. A pool does not
  stop, so their number has a limit, 100 by default:

      config :http_client, max_proxy_pools: 100

  Over the limit, a request through a new proxy gives an error with `kind: :pool_limit`.

  ## Request Options

    * `:proxy` - a proxy map (`:scheme`, `:address`, `:port`, `:opts`) or a list of them.
      It replaces the `:proxy` of the application config, and `nil` gives a direct
      connection. The response keeps the used proxy: `Response.get_private(response, :proxy)`.

    * `:tls_versions` - for example `[:"tlsv1.2"]`. The default is the choice of Mint.
  """

  alias HTTPClient.Adapters.Finch.Config
  alias HTTPClient.{Error, Request, Response}

  @type method() :: Finch.Request.method()
  @type url() :: Finch.Request.url()
  @type headers() :: Finch.Request.headers()
  @type body() :: Finch.Request.body()
  @type options() :: keyword()

  @doc """
  Performs the request using `Finch`. Sends the parts of the response to the sink.
  """
  # A repeat does not make room for a new pool, so the error has the no-repeat mark.
  def perform_request(%{private: %{pool_error: error}} = request) do
    {Request.put_private(request, :repeat?, false), error}
  end

  def perform_request(%{private: %{finch_name: name}} = request) do
    finch_request = Finch.build(request.method, request.url, request.headers, request.body)
    finch_options = finch_options(request)

    case Finch.stream_while(finch_request, name, {request, []}, &handle/2, finch_options) do
      {:ok, {request, response}} -> {request, new_response(request, response)}
      {:error, exception, {request, _response}} -> {request, exception}
    end
  rescue
    error in RuntimeError -> pool_timeout(request, error, __STACKTRACE__)
  end

  defp handle({:data, _data} = part, {request, response}) do
    {next, request} = Request.send_to_sink(request, part)
    {next, {request, response}}
  end

  defp handle({key, _value} = part, {request, response}) do
    {next, request} = Request.send_to_sink(request, part)
    {next, {request, [part | Keyword.delete(response, key)]}}
  end

  defp new_response(request, response) do
    [request_url: request.url]
    |> Keyword.merge(response)
    |> Response.new()
    |> put_proxy(request.private.proxy)
  end

  @pool_timeout "Finch was unable to provide a connection"

  # Finch raises a `RuntimeError` when no connection of the pool is free in time.
  defp pool_timeout(request, error, stacktrace) do
    if String.starts_with?(error.message, @pool_timeout) do
      {request, %Error{reason: error.message, kind: :pool_timeout}}
    else
      reraise error, stacktrace
    end
  end

  @doc false
  def proxy(request) do
    proxy = request_proxy(request)

    case pool_name(proxy, request.options[:tls_versions]) do
      {:ok, name} -> put_pool(request, name, proxy)
      {:error, error} -> Request.put_private(request, :pool_error, error)
    end
  end

  defp put_pool(request, name, proxy) do
    request
    |> Request.put_private(:finch_name, name)
    |> Request.put_private(:proxy, proxy_url(proxy))
  end

  @finch_option_keys [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy]

  defp finch_options(request) do
    request.options
    |> prepare_options()
    |> limit_time(request.private)
  end

  defp prepare_options(options) do
    options
    |> Enum.map(&normalize_option/1)
    |> Keyword.take(@finch_option_keys)
  end

  # The Finch defaults are 5 and 15 seconds.
  defp limit_time(options, %{time_left: time_left}) do
    options
    |> Keyword.update(:request_timeout, time_left, &min(&1, time_left))
    |> Keyword.update(:pool_timeout, min(5_000, time_left), &min(&1, time_left))
    |> Keyword.update(:receive_timeout, min(15_000, time_left), &min(&1, time_left))
  end

  defp limit_time(options, _private), do: options

  defp normalize_option({:timeout, value}), do: {:pool_timeout, value}
  defp normalize_option({:recv_timeout, value}), do: {:receive_timeout, value}
  defp normalize_option({key, value}), do: {key, value}

  defp request_proxy(request) do
    request.options
    |> configured_proxy()
    |> pick_proxy()
  end

  defp configured_proxy(%{proxy: proxy}), do: proxy
  defp configured_proxy(_options), do: Application.get_env(:http_client, :proxy)

  defp pick_proxy([]), do: nil
  defp pick_proxy(proxies) when is_list(proxies), do: Enum.random(proxies)
  defp pick_proxy(proxy), do: proxy

  # The URL leaves out the proxy options, because they can hold credentials.
  defp proxy_url(nil), do: nil
  defp proxy_url(proxy), do: "#{proxy.scheme}://#{proxy.address}:#{proxy.port}"

  defp pool_name(nil, nil), do: {:ok, HTTPClient.Finch}

  defp pool_name(proxy, tls_versions) do
    name = "Pool_#{pool_key({proxy, tls_versions})}"

    case running_pool(name) do
      nil -> start_pool(name, proxy, tls_versions)
      pool -> {:ok, pool}
    end
  end

  # The name of a known pool is an atom that exists, so this lookup makes no new atom.
  defp running_pool(name) do
    pool = Module.safe_concat(HTTPClient.FinchSupervisor, name)
    if Process.whereis(pool), do: pool
  rescue
    ArgumentError -> nil
  end

  # The limit check comes before the new atom, because the atom table has no cleanup.
  defp start_pool(name, proxy, tls_versions) do
    if Config.proxy_pool_count() < Config.max_proxy_pools() do
      pool = Module.concat(HTTPClient.FinchSupervisor, name)
      pools = %{default: [conn_opts: proxy_options(proxy) ++ tls_options(tls_versions)]}

      HTTPClient.FinchSupervisor
      |> DynamicSupervisor.start_child({Finch, name: pool, pools: pools})
      |> started_pool(pool)
    else
      {:error, pool_limit_error()}
    end
  end

  defp started_pool({:ok, _pid}, pool), do: {:ok, pool}
  defp started_pool({:error, {:already_started, _pid}}, pool), do: {:ok, pool}
  defp started_pool({:error, :max_children}, _pool), do: {:error, pool_limit_error()}

  defp pool_limit_error do
    reason = "the limit of #{Config.max_proxy_pools()} proxy pools is full"
    %Error{reason: reason, kind: :pool_limit}
  end

  defp put_proxy(response, nil), do: response
  defp put_proxy(response, proxy), do: Response.put_private(response, :proxy, proxy)

  defp proxy_options(nil), do: []

  defp proxy_options(proxy) do
    [proxy: Config.proxy_address(proxy), proxy_headers: compose_proxy_headers(proxy)]
  end

  defp tls_options(nil), do: []
  defp tls_options(versions), do: [transport_opts: [versions: versions]]

  defp compose_proxy_headers(%{opts: opts}) do
    Keyword.get(opts, :proxy_headers, [])
  end

  defp pool_key(opts) do
    opts
    |> :erlang.term_to_binary()
    |> :erlang.md5()
    |> Base.url_encode64(padding: false)
  end
end
