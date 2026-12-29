defmodule HTTPClient.Error do
  @moduledoc """
  An error of a request.

  Without the steps pipeline, `:reason` is the reason of the adapter, usually an atom.
  With `use HTTPClient, pipeline: :steps`, it is the message of the exception, as text, and
  `:kind` is its cause as an atom:

    * `:econnrefused`, `:nxdomain` and similar - the server did not get the request
    * `:connect_timeout` - the connection did not open in time, so the server did not get
      the request. Only Finch on HTTP/1 gives it, other connections give `:timeout`
    * `:pool_timeout` - no free connection in time, so the server did not get the request
    * `:proxy` - the proxy did not open the tunnel, so the server did not get the request
    * `:pool_limit` - the limit of proxy pools is full. The server did not get the request,
      and a repeat does not help
    * `:timeout`, `:closed` - the server possibly got the request
    * `:decode` - the server answered, and the body is not readable
    * `:body_too_large` - the body is over the `:max_body` limit
    * `:too_many_redirects`
    * `:private_address` - the host is a private address, and `private_addresses: false`
    * `:deadline` - the `:deadline` of the call ended before a complete response
    * `:unknown` - an exception with no atom reason

  The legacy pipeline sets `:kind` also, so a caller can match on it before it moves.

  `:response` holds the response behind a `:decode`, `:body_too_large` or
  `:too_many_redirects` error, with the raw body if there is one. It is `nil` for the others.
  """

  @type t() :: %__MODULE__{
          reason: term(),
          kind: atom() | nil,
          response: HTTPClient.Response.t() | nil
        }

  defexception [:reason, :kind, :response]

  @impl true
  def exception(reason) when is_atom(reason) or is_binary(reason) do
    %__MODULE__{reason: reason}
  end

  def exception(fields) when is_list(fields), do: struct!(__MODULE__, fields)

  @impl true
  def message(%__MODULE__{reason: reason}) when is_binary(reason) or is_atom(reason) do
    "#{reason}"
  end

  def message(%__MODULE__{reason: reason}), do: inspect(reason)

  @doc false
  def wrap(%__MODULE__{} = error), do: error

  def wrap(exception) do
    %__MODULE__{reason: Exception.message(exception), kind: kind(exception)}
  end

  @doc false
  def kind(%__MODULE__{kind: kind}) when not is_nil(kind), do: kind
  def kind(%{reason: :timeout, phase: :connect}), do: :connect_timeout
  def kind(%{reason: reason}) when is_atom(reason) and not is_nil(reason), do: reason

  def kind(%{reason: reason}) when is_tuple(reason) and is_atom(elem(reason, 0)) do
    elem(reason, 0)
  end

  def kind(_exception), do: :unknown

  @not_sent [
    :connect_timeout,
    :pool_timeout,
    :proxy,
    :proxy_error,
    :econnrefused,
    :nxdomain,
    :ehostunreach,
    :enetunreach
  ]

  @doc false
  # True if the server did not get the request. A repeat then cannot send a write two times.
  def not_sent?(%{phase: :connect}), do: true
  def not_sent?(exception), do: kind(exception) in @not_sent

  if Code.ensure_loaded?(Jason.Encoder) do
    defimpl Jason.Encoder do
      def encode(error, opts), do: Jason.Encode.map(%{reason: error.reason}, opts)
    end
  end

  if Code.ensure_loaded?(JSON.Encoder) do
    defimpl JSON.Encoder do
      def encode(error, encoder), do: encoder.(%{reason: error.reason}, encoder)
    end
  end
end
