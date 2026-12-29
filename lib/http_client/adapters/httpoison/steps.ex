defmodule HTTPClient.Adapters.HTTPoison.Steps do
  @moduledoc """
  The HTTPoison adapter of the steps pipeline (`use HTTPClient, pipeline: :steps`).
  """

  alias HTTPClient.{Request, Response}

  @type method() :: HTTPoison.Request.method()
  @type url() :: HTTPoison.Request.url()
  @type headers() :: HTTPoison.Request.headers()
  @type body() :: HTTPoison.Request.body()
  @type options() :: HTTPoison.Request.options()

  @doc """
  Performs the request using `HTTPoison`. Sends the full body to the sink as one part.
  """
  def perform_request(request) do
    options = httpoison_options(request)

    case HTTPoison.request(request.method, request.url, request.body, request.headers, options) do
      {:ok, %{status_code: status, body: body, headers: headers}} ->
        request = send_parts(request, status: status, headers: headers, data: body)
        {request, Response.new(status: status, headers: headers, request_url: request.url)}

      {:error, exception} ->
        {request, exception}
    end
  end

  # The `put_params` step already put `:params` into the URL. HTTPoison adds them again.
  defp httpoison_options(request) do
    request.options
    |> Map.delete(:params)
    |> limit_time(request.private)
    |> Map.to_list()
  end

  # The hackney default is 5 seconds.
  defp limit_time(options, %{time_left: time_left}) do
    Map.update(options, :recv_timeout, min(5_000, time_left), &min(&1, time_left))
  end

  defp limit_time(options, _private), do: options

  defp send_parts(request, parts), do: Enum.reduce(parts, request, &send_part/2)

  defp send_part(part, request) do
    {_next, request} = Request.send_to_sink(request, part)
    request
  end

  @doc false
  def proxy(request) do
    update_in(request.options, &setup_proxy/1)
  end

  defp setup_proxy(options) do
    case Application.get_env(:http_client, :proxy, nil) do
      nil -> options
      proxies -> add_proxy(options, proxies)
    end
  end

  defp add_proxy(options, proxy) when is_map(proxy) do
    Map.put(options, :proxy, "#{proxy.scheme}://#{proxy.address}:#{proxy.port}")
  end

  defp add_proxy(options, proxies) when is_list(proxies) do
    add_proxy(options, Enum.random(proxies))
  end
end
