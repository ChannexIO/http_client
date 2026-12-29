defmodule HTTPClient.Steps do
  @log_levels [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug]

  # Each step option has a row. The `:*` row lets the options of the adapter through.
  # The defaults here are for the docs: the steps read the options of the caller.
  @options_schema [
    retry: [
      type: :any,
      doc: """
      When to repeat the request. See `HTTPClient.Retry` for the values.\
      """
    ],
    retry_budget: [
      type: :boolean,
      default: true,
      doc: """
      `false` takes the request out of the retry budget of its host. The budget runs \
      only with the `:retry_budget` application config. See `HTTPClient.RetryBudget`.\
      """
    ],
    deadline: [
      type: :non_neg_integer,
      doc: """
      Milliseconds for the full call, with all its attempts and delays. There is no end \
      time by default. See `put_deadline/1`.\
      """
    ],
    max_body: [
      type: :non_neg_integer,
      doc: """
      The largest response body in bytes, as the server sends it and also after \
      decompression. There is no limit by default. See "Large bodies".\
      """
    ],
    into: [
      type: {:custom, __MODULE__, :validate_into, []},
      doc: """
      `{acc, fun}`, where `fun` gets each chunk of a 2xx body. See "Large bodies".\
      """
    ],
    raw: [
      type: :boolean,
      default: false,
      doc: """
      `true` returns the body as the server sends it, with no decompression and no \
      decoding.\
      """
    ],
    decode_body: [
      type: :boolean,
      default: true,
      doc: """
      `false` returns the body after decompression, with no decoding.\
      """
    ],
    follow_redirects: [
      type: :boolean,
      default: true,
      doc: """
      `false` returns a redirect response and does not follow it.\
      """
    ],
    max_redirects: [
      type: :non_neg_integer,
      default: 10,
      doc: """
      The largest number of redirects. The request after the limit gives an error with \
      `kind: :too_many_redirects`.\
      """
    ],
    location_trusted: [
      type: :boolean,
      default: false,
      doc: """
      `true` sends the credentials with a redirect to any host, and follows a redirect from \
      HTTPS to HTTP.\
      """
    ],
    sensitive_headers: [
      type: {:list, :string},
      default: [],
      doc: """
      More names of headers that hold credentials. See "Credentials".\
      """
    ],
    redirect_log_level: [
      type: {:in, [false | @log_levels]},
      default: :debug,
      doc: """
      The level of the log line for each redirect. `false` gives no line.\
      """
    ],
    private_addresses: [
      type: :boolean,
      default: true,
      doc: """
      `false` refuses a request or a redirect to a loopback, private or link-local address, \
      with `kind: :private_address`. See `check_address/2`.\
      """
    ],
    logger_context: [
      type: :any,
      doc: """
      A label for the logs. If set, each attempt that ends with an exception gives one error \
      line with this label and the proxy URL.\
      """
    ],
    params: [
      type: :any,
      doc: """
      The query parameters, added to the query of the URL.\
      """
    ],
    auth: [
      type: :any,
      doc: """
      The `authorization` header: a string, `{:basic, tuple}` or `{:bearer, token}`. See \
      `auth/1`.\
      """
    ],
    proxy: [
      type: :any,
      doc: """
      The proxy of the request. See the steps module of the adapter.\
      """
    ],
    tls_versions: [
      type: :any,
      doc: """
      The TLS versions, for example `[:"tlsv1.2"]`. Only the Finch adapter supports it.\
      """
    ],
    *: [type: :any]
  ]

  @options_schema_wrapped NimbleOptions.new!(@options_schema)
  # `NimbleOptions.docs/1` gives no text for a schema with a `:*` row.
  @documented_options Keyword.delete(@options_schema, :*)
  @step_options Keyword.keys(@documented_options)

  @moduledoc """
  The built-in steps. See `HTTPClient.Request` for the two forms of a step.

  ## Options

  #{NimbleOptions.docs(@documented_options)}

  ## Large bodies

    * `:max_body` - the largest response body in bytes, as the server sends it and also
      after decompression. Over the limit the download or the decompression stops, and the
      result is an error with `kind: :body_too_large`. There is no limit by default, so set
      it for a server that you do not control: a small compressed body can hold gigabytes.
      A zstd body gets the check only after its decompression.

    * `:into` - `{acc, fun}`. `fun` gets each chunk of a 2xx body and the accumulator, and
      returns `{:cont, acc}` or `{:halt, acc}`. The last `acc` is the `:body` of the response.
      The body is not decoded. The request asks for no compression. If the server compresses
      the body in any case, `fun` gets the plain body in one chunk.

  The body of another status does not go to `fun`, so redirects, the retry by status and
  the decoding of an error work as usual.

  After the first chunk goes to `fun`, or over the limit, the request does not repeat, with
  any `:retry` option. `fun` thus never gets the same data two times in one call.

  Only the Finch adapter supports these two options.

  ## Credentials

  The `authorization`, `cookie`, `set-cookie`, `proxy-authorization`, `x-api-key`, `api-key`
  and `x-auth-token` headers hold credentials. A redirect to another host drops them, and
  the telemetry events hide their values. The `:sensitive_headers` option adds header names
  to this list.

  ## Option names

  An option that the steps do not know goes to the adapter. A name that is almost the name
  of a step option raises `ArgumentError`, for example the `:follow_redirect` of HTTPoison.
  """

  require Logger

  alias HTTPClient.Adapters.Finch
  alias HTTPClient.{Error, Request, Response, Retry, RetryBudget, Sleeper, Telemetry}

  @sensitive_headers ~w(authorization cookie set-cookie proxy-authorization x-api-key api-key x-auth-token)
  @redacted "[redacted]"

  @doc false
  def step_options, do: @step_options

  @doc """
  Adds the default steps, from the first one to the one next to the adapter.

  The steps before `:retry` run one time. Each attempt and each redirect runs the steps
  after it again, so that each one picks its proxy and sends its telemetry events.
  """
  def put_default_steps(request) do
    adapter = request.adapter

    steps = [
      validate_options: &__MODULE__.validate_options/1,
      encode_headers: &__MODULE__.encode_headers/1,
      put_default_headers: &__MODULE__.put_default_headers/1,
      encode_body: &__MODULE__.encode_body/1,
      auth: &__MODULE__.auth/1,
      put_params: &__MODULE__.put_params/1,
      put_deadline: &__MODULE__.put_deadline/1,
      retry: &__MODULE__.retry/2,
      decode_body: &__MODULE__.decode_body/2,
      collect_body: &__MODULE__.collect_body/2,
      decompress_body: &__MODULE__.decompress_body/2,
      follow_redirects: &__MODULE__.follow_redirects/2,
      check_address: &__MODULE__.check_address/2,
      limit_time: &__MODULE__.limit_time/2,
      proxy: &adapter.proxy/1,
      attempt: &__MODULE__.attempt/2,
      limit_body: &__MODULE__.limit_body/2
    ]

    %{request | steps: steps}
  end

  @doc """
  Adds common request headers.

  Currently the following headers are added:

    * `"accept-encoding"` - `"gzip"`, or `"identity"` with the `:into` option

  """
  def put_default_headers(%{options: %{into: into}} = request) when not is_nil(into) do
    put_new_header(request, "accept-encoding", "identity")
  end

  def put_default_headers(request) do
    put_new_header(request, "accept-encoding", "gzip")
  end

  @doc """
  Sets request authentication.

    * `:auth` - sets the `authorization` header:

        * `string` - sets to this value;

        * `{:basic, tuple}` - uses Basic HTTP authentication;

        * `{:bearer, token}` - uses Bearer HTTP authentication;

  """
  def auth(request) do
    auth(request, Map.get(request.options, :auth))
  end

  defp auth(request, nil), do: request

  defp auth(request, authorization) when is_binary(authorization) do
    put_new_header(request, "authorization", authorization)
  end

  defp auth(request, {:bearer, token}) when is_binary(token) do
    put_new_header(request, "authorization", "Bearer #{token}")
  end

  defp auth(request, {:basic, data}) when is_tuple(data) do
    0
    |> Range.new(tuple_size(data) - 1)
    |> Enum.map_join(":", &"#{elem(data, &1)}")
    |> Base.encode64()
    |> then(&put_new_header(request, "authorization", "Basic #{&1}"))
  end

  @doc """
  Encodes request headers.

  Turns atom header names into strings, replacing `-` with `_`. For example, `:user_agent` becomes
  `"user-agent"`. Non-atom header names are kept as is.

  If a header value is a `NaiveDateTime` or `DateTime`, it is encoded as "HTTP date". Otherwise,
  the header value is encoded with `String.Chars.to_string/1`.
  """
  def encode_headers(request) do
    headers =
      for {name, value} <- request.headers do
        {prepare_header_name(name), prepare_header_value(value)}
      end

    %{request | headers: headers}
  end

  @doc """
  Encodes the request body.

  ## Request Options

    * `:form` - if set, encodes the request body as form data (using `URI.encode_query/1`).

    * `:json` - if set, encodes the request body as JSON (with `HTTPClient.json_library/0`), sets
                the `accept` header to `application/json`, and the `content-type`
                header to `application/json`.

  """
  def encode_body(%{body: {:form, data}} = request) do
    request
    |> Map.put(:body, URI.encode_query(data))
    |> put_new_header("content-type", "application/x-www-form-urlencoded")
  end

  def encode_body(%{body: {:json, data}} = request) do
    request
    |> Map.put(:body, HTTPClient.json_library().encode_to_iodata!(data))
    |> put_new_header("content-type", "application/json")
    |> put_new_header("accept", "application/json")
  end

  def encode_body(request), do: request

  @doc """
  Adds params to request query string.
  """
  def put_params(request) do
    put_params(request, get_options(request.options, :params))
  end

  defp put_params(request, []) do
    request
  end

  defp put_params(request, params) do
    encoded = URI.encode_query(params)

    update_in(request.url.query, fn
      nil -> encoded
      query -> query <> "&" <> encoded
    end)
  end

  @doc """
  Sets the end time of the full call, with all its attempts and delays.

  ## Request Options

    * `:deadline` - milliseconds from the start of the call. There is no end time by default.
      The retry step does not start a delay that ends after the end time, and returns the
      last result. An attempt gets only the time that remains. An attempt that is not
      complete at the end time gives an error with `kind: :deadline`, and does not repeat.
      With the HTTPoison adapter an attempt can end later, by its `:recv_timeout`.
      The limit does not cover the connect phase: an attempt to a host that does not
      answer ends at the connect timeout of the pool, about 5 seconds with Finch.

  """
  def put_deadline(%{options: %{deadline: deadline}} = request) when is_integer(deadline) do
    Request.put_private(request, :deadline, now() + deadline)
  end

  def put_deadline(request), do: request

  @doc """
  Gives an attempt the time that remains before the end time. See `put_deadline/1`.
  """
  def limit_time(%{private: %{deadline: deadline}} = request, next) do
    case deadline - now() do
      time_left when time_left <= 0 ->
        {no_repeat(request), deadline_error()}

      time_left ->
        request
        |> Request.put_private(:time_left, time_left)
        |> next.()
        |> check_deadline(deadline)
    end
  end

  def limit_time(request, next), do: next.(request)

  defp check_deadline({request, exception}, deadline) when is_exception(exception) do
    if now() >= deadline do
      {no_repeat(request), deadline_error()}
    else
      {request, exception}
    end
  end

  defp check_deadline(request_response, _deadline), do: request_response

  defp deadline_error, do: %Error{reason: "the deadline of the call is over", kind: :deadline}

  defp fits_deadline?(%{private: %{deadline: deadline}}, delay), do: now() + delay < deadline
  defp fits_deadline?(_request, _delay), do: true

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Runs one attempt: sends the telemetry start and stop events around the adapter, and gives
  the response headers lowercase names.

  The `:logger_context` option adds an error line for an exception.
  """
  def attempt(request, next) do
    url = to_string(%{request.url | userinfo: nil})
    metadata = %{adapter: request.adapter, method: request.method, url: url}
    headers = redact(request.headers, request)
    start_time = Telemetry.start(:request, Map.put(metadata, :headers, headers))

    {request, response_or_exception} = run_attempt(request, next, start_time, metadata)
    response_or_exception = downcase_headers(response_or_exception)

    log_exception(request, response_or_exception)
    stop_metadata = enrich_metadata(metadata, response_or_exception, request)
    Telemetry.stop(:request, start_time, stop_metadata)
    {request, response_or_exception}
  end

  # A raise, for example from the `:into` function, must not leave a start event open.
  defp run_attempt(request, next, start_time, metadata) do
    next.(request)
  catch
    kind, reason ->
      Telemetry.exception(:request, start_time, kind, reason, __STACKTRACE__, metadata)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp redact(headers, request) do
    names = sensitive_headers(request)
    Enum.map(headers, &redact_header(&1, names))
  end

  defp redact_header({name, value}, names) do
    if String.downcase(name) in names, do: {name, @redacted}, else: {name, value}
  end

  defp sensitive_headers(%{options: %{sensitive_headers: names}}) when is_list(names) do
    @sensitive_headers ++ Enum.map(names, &String.downcase/1)
  end

  defp sensitive_headers(_request), do: @sensitive_headers

  defp downcase_headers(%Response{} = response) do
    %{response | headers: downcase(response.headers), trailers: downcase(response.trailers)}
  end

  defp downcase_headers(exception), do: exception

  defp downcase(headers) do
    for {name, value} <- headers, do: {prepare_header_name(name), value}
  end

  defp log_exception(%{options: %{logger_context: context}} = request, exception)
       when is_exception(exception) and not is_nil(context) do
    proxy = Request.get_private(request, :proxy) || "none"
    Logger.error("http_client #{context}, proxy: #{proxy}. #{Exception.message(exception)}")
  end

  defp log_exception(_request, _response_or_exception), do: :ok

  defp enrich_metadata(metadata, exception, _request) when is_exception(exception) do
    Map.put(metadata, :error, Exception.message(exception))
  end

  defp enrich_metadata(metadata, response, request) do
    metadata
    |> Map.put(:headers, redact(response.headers, request))
    |> Map.put(:status_code, response.status)
  end

  @doc """
  Stops the download over the `:max_body` limit. See the module documentation.
  """
  def limit_body(%{options: %{max_body: max}} = request, next) when is_integer(max) do
    {request, response_or_exception} =
      request
      |> Request.push_sink(0, &count_part(&1, &2, &3, max))
      |> next.()

    {size, request} = Request.pop_sink(request)

    if size > max do
      body_too_large(request, response_or_exception, max)
    else
      {request, response_or_exception}
    end
  end

  def limit_body(request, next), do: next.(request)

  defp count_part({:data, data} = part, size, sink, max) do
    size = size + byte_size(data)

    if size > max do
      {:halt, size, sink}
    else
      forward(part, size, sink)
    end
  end

  defp count_part(part, size, sink, _max), do: forward(part, size, sink)

  defp forward(part, state, sink) do
    {next, sink} = Request.forward(sink, part)
    {next, state, sink}
  end

  defp body_too_large(request, response_or_exception, max) do
    reason = "the response body is over the limit of #{max} bytes"

    error = %Error{
      reason: reason,
      kind: :body_too_large,
      response: response(response_or_exception)
    }

    {no_repeat(request), error}
  end

  defp response(%Response{} = response), do: response
  defp response(_exception), do: nil

  defp max_body(%{options: %{max_body: max}}) when is_integer(max), do: max
  defp max_body(_request), do: :infinity

  @doc """
  Collects the parts of the response into its body, or gives them to `:into`. See the
  module documentation.
  """
  def collect_body(request, next) do
    state = %{status: nil, into: Map.get(request.options, :into), chunks: [], streamed?: false}

    {request, response_or_exception} =
      request
      |> Request.push_sink(state, &collect_part/3)
      |> next.()

    {state, request} = Request.pop_sink(request)
    request = if state.streamed?, do: no_repeat(request), else: request
    {request, put_body(response_or_exception, state)}
  end

  defp collect_part({:status, status}, state, sink), do: {:cont, %{state | status: status}, sink}

  defp collect_part({:data, data}, %{into: {acc, fun}, status: status} = state, sink)
       when status in 200..299 do
    {next, acc} = fun.(data, acc)
    {next, %{state | into: {acc, fun}, streamed?: true}, sink}
  end

  defp collect_part({:data, data}, state, sink) do
    {:cont, %{state | chunks: [state.chunks | data]}, sink}
  end

  defp collect_part(_part, state, sink), do: {:cont, state, sink}

  defp put_body(%Response{status: status} = response, %{into: {acc, _fun}})
       when status in 200..299 do
    %{response | body: acc}
  end

  defp put_body(%Response{} = response, state) do
    %{response | body: IO.iodata_to_binary(state.chunks)}
  end

  defp put_body(exception, _state), do: exception

  # The retry step obeys this mark, for a result that a repeat cannot make better or safe.
  defp no_repeat(request), do: Request.put_private(request, :repeat?, false)

  @doc """
  Decodes response body based on the detected format.

  Supported formats:

  | Format | Decoder                                                          |
  | ------ | ---------------------------------------------------------------- |
  | json   | `decode!/1` of `HTTPClient.json_library/0`                       |
  | gzip   | `:zlib.gunzip/1`                                                 |

  A 2xx or 3xx body that does not decode gives an `HTTPClient.Error` with `kind: :decode`.
  The server took that request, so there is no retry. With another status, the body stays raw.
  """
  def decode_body(request, next) do
    case next.(request) do
      {request, %Response{} = response} -> decode(request, response)
      request_exception -> request_exception
    end
  end

  defp decode(request, %{body: ""} = response), do: {request, response}

  # With `:into`, a 2xx body belongs to the caller.
  defp decode(%{options: %{into: into}} = request, %{status: status} = response)
       when not is_nil(into) and status in 200..299 do
    {request, response}
  end

  defp decode(request, response) when request.options.raw == true do
    {request, response}
  end

  defp decode(request, response) when request.options.decode_body == false do
    {request, response}
  end

  defp decode(request, response) do
    case format(request, response) do
      "json" ->
        update_body(request, response, &decode_json/1)

      "gz" ->
        gunzip_body(request, response)

      _ ->
        {request, response}
    end
  end

  defp decode_json(body), do: HTTPClient.json_library().decode!(body)

  defp update_body(request, response, decoder) do
    {request, update_in(response.body, decoder)}
  rescue
    exception -> decode_error(request, response, exception)
  end

  defp decode_error(request, %{status: status} = response, _exception) when status >= 400 do
    {request, response}
  end

  # The error keeps the response with its raw body, so that the caller can log it.
  defp decode_error(request, response, exception) do
    reason = "could not decode the response body: " <> Exception.message(exception)
    {no_repeat(request), %Error{reason: reason, kind: :decode, response: response}}
  end

  defp gunzip_body(request, response) do
    case inflate(response.body, 31, max_body(request)) do
      {:ok, plain} -> {request, %{response | body: plain}}
      :too_large -> body_too_large(request, response, max_body(request))
    end
  rescue
    exception -> decode_error(request, response, exception)
  end

  defp format(_request, response) do
    with {_, content_type} <- List.keyfind(response.headers, "content-type", 0) do
      extension(content_type)
    end
  end

  # `MIME` does not know each `+json` type, for example `application/vnd.api+json`.
  defp extension(content_type) do
    [type | _parameters] = String.split(content_type, ";", parts: 2)

    if json_suffix?(type) do
      "json"
    else
      content_type
      |> MIME.extensions()
      |> List.first()
    end
  end

  defp json_suffix?(type) do
    type
    |> String.trim()
    |> String.downcase()
    |> String.ends_with?("+json")
  end

  @doc """
  Follows redirects.

  The original request method may be changed to GET depending on the status code:

  | Code     | Method handling                                       |
  | -------- | ----------------------------------------------------- |
  | 301, 302 | POST changes to GET with no body, the others stay     |
  | 303      | All but GET and HEAD change to GET with no body       |
  | 307, 308 | Method not changed                                    |

  A redirect to another host drops the headers with credentials (see the module
  documentation). A redirect from HTTPS to HTTP sends the request in plain text, so the
  step does not follow it and returns the redirect response.

  Options: `:follow_redirects`, `:max_redirects`, `:location_trusted`, `:sensitive_headers`
  and `:redirect_log_level`. See the module documentation.
  """
  def follow_redirects(request, next) when request.options.follow_redirects == false do
    next.(request)
  end

  def follow_redirects(request, next), do: follow_redirects(request, next, 0)

  defp follow_redirects(request, next, redirect_count) do
    {returned, response_or_exception} = next.(request)

    case redirect_location(request, response_or_exception) do
      nil ->
        {returned, response_or_exception}

      location ->
        max_redirects = Map.get(request.options, :max_redirects, 10)

        if redirect_count < max_redirects do
          request
          |> build_redirect_request(response_or_exception, location)
          |> follow_redirects(next, redirect_count + 1)
        else
          reason = "too many redirects (#{max_redirects})"

          error = %Error{
            reason: reason,
            kind: :too_many_redirects,
            response: response_or_exception
          }

          {no_repeat(returned), error}
        end
    end
  end

  defp redirect_location(request, %Response{status: status, headers: headers})
       when status in [301, 302, 303, 307, 308] do
    case get_header(headers, "location") do
      nil -> nil
      location -> safe_location(request, location)
    end
  end

  defp redirect_location(_request, _response_or_exception), do: nil

  defp safe_location(request, location) do
    if downgrade?(request, location) do
      log_level = Map.get(request.options, :redirect_log_level, :debug)
      log_redirect(log_level, "no redirect from HTTPS to HTTP: ", location)
      nil
    else
      location
    end
  end

  defp downgrade?(%{options: %{location_trusted: true}}, _location), do: false

  defp downgrade?(request, location) do
    request.url.scheme == "https" and location_url(request, location).scheme == "http"
  end

  defp location_url(request, location) do
    %{URI.merge(request.url, URI.parse(location)) | userinfo: nil}
  end

  defp build_redirect_request(request, response, location) do
    log_level = Map.get(request.options, :redirect_log_level, :debug)
    log_redirect(log_level, "redirecting to ", location)
    location_trusted = Map.get(request.options, :location_trusted)
    location_url = location_url(request, location)

    request
    |> remove_credentials_if_untrusted(location_trusted, location_url)
    |> put_redirect_request_method(response.status)
    |> put_redirect_location(location_url)
  end

  defp log_redirect(false, _text, _location), do: :ok

  defp log_redirect(level, text, location) do
    url = %{URI.parse(location) | userinfo: nil}
    Logger.log(level, ["follow_redirects: ", text, to_string(url)])
  end

  defp put_redirect_location(request, location_url) do
    put_in(request.url, location_url)
  end

  defp put_redirect_request_method(request, status) when status in [307, 308], do: request

  defp put_redirect_request_method(%{method: method} = request, _) when method in [:get, :head],
    do: request

  defp put_redirect_request_method(%{method: method} = request, status)
       when method != :post and status != 303, do: request

  defp put_redirect_request_method(request, _status) do
    headers = Enum.reject(request.headers, &content_header?/1)
    %{request | method: :get, body: "", headers: headers}
  end

  defp content_header?({name, _value}) do
    name in ["content-type", "content-length", "content-encoding", "transfer-encoding"]
  end

  defp remove_credentials_if_untrusted(request, true, _), do: request

  defp remove_credentials_if_untrusted(request, _, location_url) do
    if {location_url.host, location_url.scheme, location_url.port} ==
         {request.url.host, request.url.scheme, request.url.port} do
      request
    else
      remove_credentials(request)
    end
  end

  defp remove_credentials(request) do
    names = sensitive_headers(request)
    headers = Enum.reject(request.headers, &credentials_header?(&1, names))
    request = update_in(request.options, &Map.delete(&1, :auth))
    %{request | headers: headers}
  end

  defp credentials_header?({name, _value}, names), do: name in names

  @doc """
  Refuses a request to a private address, for a URL that a customer gives.

  With `private_addresses: false`, the check runs for the first request and for each
  redirect. A refused request does not repeat.

  The step resolves the host name, and the adapter resolves it again for the connection.
  A DNS server that changes its answer between the two can thus pass the check.
  """
  def check_address(%{options: %{private_addresses: false}} = request, next) do
    if private_host?(request.url.host) do
      reason = "the host #{request.url.host} is a private address"
      {no_repeat(request), %Error{reason: reason, kind: :private_address}}
    else
      next.(request)
    end
  end

  def check_address(request, next), do: next.(request)

  defp private_host?(host) do
    host
    |> String.to_charlist()
    |> addresses()
    |> Enum.any?(&private_address?/1)
  end

  defp addresses(host) do
    case :inet.parse_address(host) do
      {:ok, address} -> [address]
      {:error, :einval} -> resolve(host, :inet) ++ resolve(host, :inet6)
    end
  end

  defp resolve(host, family) do
    case :inet.getaddrs(host, family) do
      {:ok, addresses} -> addresses
      {:error, _reason} -> []
    end
  end

  defp private_address?({0, _, _, _}), do: true
  defp private_address?({10, _, _, _}), do: true
  defp private_address?({127, _, _, _}), do: true
  defp private_address?({169, 254, _, _}), do: true
  defp private_address?({192, 168, _, _}), do: true
  defp private_address?({172, second, _, _}) when second in 16..31, do: true
  defp private_address?({100, second, _, _}) when second in 64..127, do: true
  defp private_address?({0, 0, 0, 0, 0, 0, 0, last}) when last in [0, 1], do: true
  defp private_address?({first, _, _, _, _, _, _, _}) when first in 0xFC00..0xFDFF, do: true
  defp private_address?({first, _, _, _, _, _, _, _}) when first in 0xFE80..0xFEBF, do: true

  # An IPv4 address in the IPv6 form, `::ffff:10.0.0.1`.
  defp private_address?({0, 0, 0, 0, 0, 0xFFFF, high, low}) do
    private_address?({div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)})
  end

  defp private_address?(_address), do: false

  @doc """
  Decompresses the response body based on the `content-encoding` header.

  Supports gzip, deflate, and zstd with `HTTPClient.zstd_library/0`, which is there on
  Erlang/OTP 28 or later with no configuration. The default request asks for gzip only. Set
  the `accept-encoding` header to `"zstd, gzip"` to ask for zstd.
  """
  def decompress_body(request, next) when request.options.raw == true, do: next.(request)

  def decompress_body(request, next) do
    {request, response_or_exception} =
      request
      |> Request.push_sink(:pass, &encoded_part/3)
      |> next.()

    {state, request} = Request.pop_sink(request)

    case {state, response_or_exception} do
      {{algorithms, chunks}, %Response{} = response} ->
        decompress_held(request, response, algorithms, IO.iodata_to_binary(chunks))

      _ ->
        {request, response_or_exception}
    end
  end

  # A compressed body stays in this layer until its end. Another body goes on in chunks.
  defp encoded_part({:headers, headers} = part, _state, sink) do
    case get_content_encoding_header(headers) do
      [] -> forward(part, :pass, sink)
      algorithms -> forward(part, {algorithms, []}, sink)
    end
  end

  defp encoded_part({:data, data}, {algorithms, chunks}, sink) do
    {:cont, {algorithms, [chunks | data]}, sink}
  end

  defp encoded_part(part, state, sink), do: forward(part, state, sink)

  defp decompress_held(request, response, _algorithms, ""), do: {request, response}

  defp decompress_held(request, response, algorithms, body) do
    case decompress_all(algorithms, body, max_body(request)) do
      {:ok, plain} -> {send_data(request, plain), drop_encoding_headers(response, plain != body)}
      :too_large -> body_too_large(request, response, max_body(request))
    end
  rescue
    exception -> decompress_error(request, response, body, exception)
  end

  # An error status keeps a body that does not decompress, and then also its headers.
  defp decompress_error(request, %{status: status} = response, body, _exception)
       when status >= 400 do
    {send_data(request, body), response}
  end

  defp decompress_error(request, response, body, exception) do
    decode_error(request, %{response | body: body}, exception)
  end

  defp send_data(request, data) do
    {_next, request} = Request.send_to_sink(request, {:data, data})
    request
  end

  defp drop_encoding_headers(response, false), do: response

  defp drop_encoding_headers(response, true) do
    %{response | headers: Enum.reject(response.headers, &encoding_header?/1)}
  end

  defp decompress_all(algorithms, body, max) do
    Enum.reduce_while(algorithms, {:ok, body}, &decompress_next(&1, &2, max))
  end

  defp decompress_next(algorithm, {:ok, body}, max) do
    case decompress(algorithm, body, max) do
      {:ok, plain} -> {:cont, {:ok, plain}}
      :too_large -> {:halt, :too_large}
    end
  end

  defp encoding_header?({name, _value}), do: name in ["content-encoding", "content-length"]

  defp decompress(gzip, body, max) when gzip in ["gzip", "x-gzip"] do
    inflate(body, 31, max)
  end

  # RFC 9110 defines "deflate" with the zlib header. Some servers send it without.
  defp decompress("deflate", body, max) do
    inflate(body, 15, max)
  rescue
    ErlangError -> inflate(body, -15, max)
  end

  defp decompress("zstd", body, max) do
    library = HTTPClient.zstd_library()

    if Code.ensure_loaded?(library) do
      body
      |> library.decompress()
      |> IO.iodata_to_binary()
      |> check_size(max)
    else
      raise "no zstd library: #{inspect(library)} is not available"
    end
  end

  defp decompress("identity", body, _max) do
    {:ok, body}
  end

  defp decompress(algorithm, _body, _max) do
    raise("unsupported decompression algorithm: #{inspect(algorithm)}")
  end

  defp check_size(plain, max) when byte_size(plain) > max, do: :too_large
  defp check_size(plain, _max), do: {:ok, plain}

  # The loop stops at the limit, so a small compressed body cannot fill the memory.
  # The window bits select gzip (31), zlib (15) or raw deflate (-15).
  defp inflate(body, window_bits, max) do
    stream = :zlib.open()

    try do
      :zlib.inflateInit(stream, window_bits)

      stream
      |> inflate_chunks(:zlib.safeInflate(stream, body), [], 0, max)
      |> end_inflate(stream)
    after
      :zlib.close(stream)
    end
  end

  defp inflate_chunks(stream, {status, output}, chunks, size, max) do
    size = size + IO.iodata_length(output)
    chunks = [chunks | output]

    cond do
      size > max ->
        :too_large

      status == :continue ->
        inflate_chunks(stream, :zlib.safeInflate(stream, []), chunks, size, max)

      status == :finished ->
        {:ok, IO.iodata_to_binary(chunks)}
    end
  end

  # `inflateEnd` raises on a body that stops before its end, as `:zlib.gunzip/1` does.
  defp end_inflate(:too_large, _stream), do: :too_large

  defp end_inflate({:ok, plain}, stream) do
    :zlib.inflateEnd(stream)
    {:ok, plain}
  end

  @doc """
  Checks the options of the steps before the request. Raises `ArgumentError` on a wrong
  value, and on a name that is almost the name of a step option.
  """
  def validate_options(request) do
    options = Enum.reject(request.options, &nil_option?/1)

    with {:error, error} <- NimbleOptions.validate(options, @options_schema_wrapped) do
      raise ArgumentError, Exception.message(error)
    end

    Retry.validate!(request.options[:retry])
    Enum.each(options, &check_option_name!/1)

    if body_options?(options) and request.adapter != Finch do
      raise ArgumentError, "only the Finch adapter supports :max_body and :into"
    end

    request
  end

  defp nil_option?({_key, value}), do: is_nil(value)

  defp body_options?(options) do
    Keyword.has_key?(options, :max_body) or Keyword.has_key?(options, :into)
  end

  @doc false
  def validate_into({_acc, fun} = into) when is_function(fun, 2), do: {:ok, into}

  def validate_into(value) do
    {:error, "expected {acc, fun} with a function of 2 arguments, got: #{inspect(value)}"}
  end

  defp check_option_name!({key, _value}) when key in @step_options, do: :ok

  defp check_option_name!({key, _value}) do
    case Enum.find(@step_options, &similar?(key, &1)) do
      nil ->
        :ok

      known ->
        raise ArgumentError, "unknown option #{inspect(key)}, did you mean #{inspect(known)}?"
    end
  end

  defp similar?(key, known), do: String.jaro_distance("#{key}", "#{known}") > 0.9

  @doc """
  Repeats a request after an error response or an exception.

  See `HTTPClient.Retry` for the `:retry` option, and `HTTPClient.RetryBudget` for the
  optional limit of the retries to one host.
  """
  def retry(request, next), do: retry(request, next, 0)

  defp retry(request, next, retry_count) do
    {returned, response_or_exception} = next.(request)

    with true <- Request.get_private(returned, :repeat?, true),
         in_budget? = RetryBudget.allow_retry?(request, response_or_exception),
         {:retry, params} <-
           Retry.decide(request, response_or_exception, retry_count, DateTime.utc_now()),
         true <- in_budget? or budget_stop(request),
         params = Retry.jitter(params),
         true <- fits_deadline?(request, params.delay) do
      log_retry(response_or_exception, retry_count, params)
      Sleeper.sleep(params.delay)
      retry(request, next, retry_count + 1)
    else
      _stop -> {returned, response_or_exception}
    end
  end

  # The retry budget of the host is empty. The event and the log line make that visible.
  defp budget_stop(request) do
    url = to_string(%{request.url | userinfo: nil})
    metadata = %{adapter: request.adapter, method: request.method, url: url}
    Telemetry.event([:retry_budget, :exhausted], %{system_time: System.system_time()}, metadata)
    Logger.warning("retry: no repeat, the retry budget of #{request.url.host} is empty")
    false
  end

  # A repeat is not an error yet, so the level is warning. The caller gets the last result.
  defp log_retry(exception, retry_count, params) when is_exception(exception) do
    Logger.warning([
      "retry: got exception. ",
      retry_message(params, retry_count),
      " ** (#{inspect(exception.__struct__)}) ",
      Exception.message(exception)
    ])
  end

  defp log_retry(response, retry_count, params) do
    message = retry_message(params, retry_count)
    Logger.warning(["retry: got response with status #{response.status}. ", message])
  end

  defp retry_message(%{type: :exponent, delay: delay}, retry_count) do
    "Will retry in #{delay}ms, retry count: #{retry_count}"
  end

  defp retry_message(%{type: :fixed, delay: delay, attempts_left: 1}, _retry_count) do
    "Will retry in #{delay}ms, 1 attempt left"
  end

  defp retry_message(%{type: :fixed, delay: delay, attempts_left: attempts}, _retry_count) do
    "Will retry in #{delay}ms, #{attempts} attempts left"
  end

  defp retry_message(%{delay: delay}, _retry_count), do: "Will retry after #{delay}ms"

  ## Utilities

  defp get_options(options, key, default \\ [])

  defp get_options(options, key, default) when is_map_key(options, key) do
    Map.get(options, key, default)
  end

  defp get_options(options, key, default), do: options[key] || default

  defp get_content_encoding_header(headers) do
    headers
    |> Enum.flat_map(fn {name, value} ->
      if String.downcase(name) == "content-encoding" do
        value
        |> String.downcase()
        |> String.split(",", trim: true)
        |> Stream.map(&String.trim/1)
      else
        []
      end
    end)
    |> Enum.reverse()
  end

  defp get_header(headers, name, default_value \\ nil) do
    Enum.find_value(headers, default_value, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  defp put_new_header(struct, name, value) do
    if Enum.any?(struct.headers, fn {key, _} -> String.downcase(key) == name end) do
      struct
    else
      put_header(struct, name, value)
    end
  end

  defp put_header(struct, name, value) do
    update_in(struct.headers, &[{name, value} | &1])
  end

  defp prepare_header_name(name) when is_atom(name) do
    name
    |> Atom.to_string()
    |> String.replace("_", "-")
    |> String.downcase()
  end

  defp prepare_header_name(name) when is_binary(name), do: String.downcase(name)

  defp prepare_header_value(%NaiveDateTime{} = naive_datetime) do
    format_http_datetime(naive_datetime)
  end

  defp prepare_header_value(%DateTime{} = datetime) do
    datetime
    |> DateTime.shift_zone!("Etc/UTC")
    |> format_http_datetime()
  end

  defp prepare_header_value(value), do: String.Chars.to_string(value)

  defp format_http_datetime(datetime) do
    Calendar.strftime(datetime, "%a, %d %b %Y %H:%M:%S GMT")
  end
end
