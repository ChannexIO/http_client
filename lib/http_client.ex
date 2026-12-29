defmodule HTTPClient do
  @external_resource "README.md"
  @moduledoc "README.md"
             |> File.read!()
             |> String.split("<!-- MDOC !-->")
             |> Enum.fetch!(1)

  alias HTTPClient.Adapter

  # `JSON` is in Elixir 1.18 or later. The check runs when this library compiles.
  @default_json_library if Code.ensure_loaded?(Jason), do: Jason, else: JSON

  @doc """
  Returns the JSON library of the steps pipeline. The default is `Jason`, or the `JSON`
  module of Elixir if `Jason` is not there.

      config :http_client, :json_library, JSON

  The module must have `decode!/1` and `encode_to_iodata!/1`, as `Jason` and the `JSON`
  module of Elixir have. Each library encodes a struct by its own protocol, so a struct
  that derives only `Jason.Encoder` does not encode with `JSON`.
  """
  def json_library do
    Application.get_env(:http_client, :json_library, @default_json_library)
  end

  @doc """
  Returns the zstd library of the steps pipeline. The default is `:zstd` of Erlang/OTP 28.

      config :http_client, :zstd_library, :ezstd

  The module must have `decompress/1`, which returns the plain body as a binary or iodata.
  """
  def zstd_library do
    Application.get_env(:http_client, :zstd_library, :zstd)
  end

  defmacro __using__(opts) do
    quote do
      opts = unquote(opts)
      @adapter Adapter.set(opts)

      @doc """
      Issues a GET request to the given url.

      See `request/5` for more detailed information.
      """
      @spec get(Adapter.url(), Adapter.headers(), Adapter.options()) :: Adapter.response()
      def get(url, headers, options) do
        Adapter.get(@adapter, url, headers, options)
      end

      @doc """
      Issues a POST request to the given url.

      See `request/5` for more detailed information.
      """
      @spec post(Adapter.url(), Adapter.body(), Adapter.headers(), Adapter.options()) ::
              Adapter.response()
      def post(url, body, headers, options) do
        Adapter.post(@adapter, url, body, headers, options)
      end

      @doc """
      Issues a PUT request to the given url.

      See `request/5` for more detailed information.
      """
      @spec put(Adapter.url(), Adapter.body(), Adapter.headers(), Adapter.options()) ::
              Adapter.response()
      def put(url, body, headers, options) do
        Adapter.put(@adapter, url, body, headers, options)
      end

      @doc """
      Issues a PATCH request to the given url.

      See `request/5` for more detailed information.
      """
      @spec patch(Adapter.url(), Adapter.body(), Adapter.headers(), Adapter.options()) ::
              Adapter.response()
      def patch(url, body, headers, options) do
        Adapter.patch(@adapter, url, body, headers, options)
      end

      @doc """
      Issues a DELETE request to the given url.

      See `request/5` for more detailed information.
      """
      @spec delete(Adapter.url(), Adapter.headers(), Adapter.options()) :: Adapter.response()
      def delete(url, headers, options) do
        Adapter.delete(@adapter, url, headers, options)
      end

      @doc """
      Issues an HTTP request with the given method to the given url.

      This function is usually used indirectly by `get/3`, `post/4`, `put/4`, etc

      Args:
        * `method` - HTTP method as an atom (`:get`, `:post`, `:put`, `:delete`, etc.)
        * `url` - target url as a binary string
        * `body` - request body
        * `headers` - HTTP headers as an keyword (e.g., `[{"Accept", "application/json"}]`)
        * `options` - Keyword list of options

      Returns `{:ok, HTTPClient.Response.t()}` if the request is successful,
      `{:error, HTTPClient.Error.t()}` otherwise.
      """
      @spec request(
              Adapter.method(),
              Adapter.url(),
              Adapter.body(),
              Adapter.headers(),
              Adapter.options()
            ) :: Adapter.response()
      def request(method, url, body, headers, options) do
        Adapter.request(@adapter, method, url, body, headers, options)
      end
    end
  end
end
