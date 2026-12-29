defmodule HTTPClient.Request do
  @moduledoc """
  The request struct, and the run of its steps.

  Struct fields:

  * `:adapter` - an implementation of adapter to use

  * `:options` - steps and adapter options

  * `:method` - the HTTP request method

  * `:url` - the HTTP request URL

  * `:headers` - the HTTP request headers

  * `:body` - the HTTP request body

  * `:steps` - the keyword list of steps, from the first one to the one next to the adapter

  * `:sink` - where the adapter sends the parts of the response. See `send_to_sink/2`

  * `:private` - a map reserved for internal use.

  ## Steps

  A step with one argument changes the request before the steps after it:

      step :: (request -> request)

  A step with two arguments is a wrapper around the steps after it and the adapter. `next`
  runs them. A wrapper can call `next` again, for example for a retry or a redirect:

      wrapper :: (request, next -> {request, response | exception})
      next :: (request -> {request, response | exception})

  ## Response parts

  The adapter does not collect the response body. It sends parts to the sink of the request:
  `{:status, integer}`, `{:headers, list}`, one `{:data, binary}` for each chunk of the body,
  and `{:trailers, list}` if the server sends headers after the body.
  A wrapper adds a layer to the sink with `push_sink/3` before it calls `next`, and takes it
  off with `pop_sink/1` after that. A layer can change, hold or stop the parts.
  """

  alias HTTPClient.{Error, Response}

  defstruct [
    :adapter,
    :sink,
    method: :get,
    url: "",
    options: [],
    headers: [],
    body: "",
    steps: [],
    private: %{}
  ]

  @type t() :: %__MODULE__{}
  @type part() ::
          {:status, integer()} | {:headers, list()} | {:data, binary()} | {:trailers, list()}

  @doc """
  Gets the value for a specific private `key`.
  """
  def get_private(request, key, default \\ nil) when is_atom(key) do
    Map.get(request.private, key, default)
  end

  @doc """
  Assigns a private `key` to `value`.
  """
  def put_private(request, key, value) when is_atom(key) do
    put_in(request.private[key], value)
  end

  @doc """
  Builds a request.
  """
  def build(adapter, method, url, options \\ []) do
    %__MODULE__{
      adapter: adapter,
      options: prepare_options(options),
      method: method,
      url: URI.parse(url),
      headers: Keyword.get(options, :headers, []),
      body: Keyword.get(options, :body, "")
    }
  end

  @doc """
  Runs the steps and the adapter.

  Returns `{:ok, response}` or `{:error, error}`.
  """
  def run(request) do
    {_request, response_or_exception} = call(request.steps, request)
    result(response_or_exception)
  end

  defp call([{_name, step} | steps], request) when is_function(step, 1) do
    call(steps, step.(request))
  end

  defp call([{_name, wrapper} | steps], request) when is_function(wrapper, 2) do
    wrapper.(request, &call(steps, &1))
  end

  defp call([], request), do: request.adapter.perform_request(request)

  @doc """
  Adds a layer to the sink. `fun` gets each part, the `state` of the layer and the sink
  below it, and returns `{:cont | :halt, state, sink}`. It sends a part on with `forward/2`.
  """
  def push_sink(request, state, fun) when is_function(fun, 3) do
    %{request | sink: {{state, request.sink}, &layer_part(fun, &1, &2)}}
  end

  defp layer_part(fun, part, {state, sink}) do
    {next, state, sink} = fun.(part, state, sink)
    {next, {state, sink}}
  end

  @doc """
  Takes the top layer off the sink. Returns its last state and the request.
  """
  def pop_sink(%{sink: {{state, sink}, _fun}} = request), do: {state, %{request | sink: sink}}

  @doc """
  Sends a part of the response to the sink of the request, for an adapter or a wrapper.

  Returns `{:cont, request}`, or `{:halt, request}` when the sink wants no more data.
  """
  def send_to_sink(request, part) do
    {next, sink} = forward(request.sink, part)
    {next, %{request | sink: sink}}
  end

  @doc """
  Sends a part to a sink, from a layer to the sink below it.
  """
  def forward(nil, _part), do: {:cont, nil}

  def forward({state, fun}, part) do
    {next, state} = fun.(part, state)
    {next, {state, fun}}
  end

  defp result(%Response{} = response) do
    {:ok, response}
  end

  defp result(exception) when is_exception(exception) do
    {:error, Error.wrap(exception)}
  end

  defp prepare_options(options) do
    options
    |> Keyword.get(:options, [])
    |> Map.new()
  end

  defimpl Inspect do
    # This struct often goes to a log. The headers, the options, the body and the user
    # part of the URL can hold credentials or personal data, so the output leaves them out.
    def inspect(request, _opts) do
      "#HTTPClient.Request<method: #{inspect(request.method)}, url: #{inspect(url(request.url))}>"
    end

    defp url(%URI{} = url), do: to_string(%{url | userinfo: nil})
    defp url(url), do: url
  end
end
