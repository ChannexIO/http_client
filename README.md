# HTTPClient

[![Docs](https://img.shields.io/badge/api-docs-green.svg?style=flat)](https://channexio.github.io/http_client/)

<!-- MDOC !-->

Facade for HTTP client.

HTTPClient is meant to be `use`'d in custom modules in order to wrap the functionalities 
provided by supported HTTP clients.

## Usage

For example, to build API clients around HTTPClient:

```elixir
defmodule GitHub do
  use HTTPClient
  
  @endpoint "https://api.github.com"
    
  def read_repo(url, headers, option) do
    get(@endpoint <> url, headers, option)
  end
end
```

This way, all requests done through the `GitHub` module will be done to the GitHub API:

    GitHub.read_repo("/repos/ChannexIO/http_client", headers, options)
    #=> will issue a GET request at https://api.github.com/repos/ChannexIO/http_client

By default requests done through HTTPoison client, to use Finch, for example, 
add `use` options:

    use HTTPClient, adapter: :finch

## Steps

By default the adapter sends each request directly and returns the raw response.
To run each request through the `HTTPClient.Steps` pipeline (retry, redirects,
body decoding), turn it on for the module:

    use HTTPClient, adapter: :finch, pipeline: :steps

The option is per module. A module without it keeps the behaviour of the earlier
versions, so one application can hold both kinds of client. Such a module raises
`ArgumentError` on an option of the steps, for example `:retry` or `:raw`, because the
legacy pipeline ignores it.

Two options control large bodies (Finch only, see `HTTPClient.Steps`):

    get(url, headers, max_body: 10_000_000)
    get(url, headers, into: {file, fn chunk, file -> {IO.binwrite(file, chunk) && :cont, file} end})

`max_body` also limits the body after decompression. Set it for a server that you do not
control. For a URL that a customer gives, refuse the private addresses also:

    get(url, headers, max_body: 1_000_000, private_addresses: false)

In a test, `HTTPClient.Test.route/2` sends the requests of that test to a local server,
for both kinds of client. The test can thus run with `async: true`.

To move a client from the `add-steps` branch, check these differences:

-   Each module needs `pipeline: :steps` in its `use HTTPClient` line. Without it, the first
    request with an option of the steps raises `ArgumentError`.
-   Each method repeats after an exception, as before. A request that must not go two
    times, for example a message or a payment, sets `retry: :safe`,
    `retry: [exceptions: :safe]` or `retry: false`. See `HTTPClient.Retry`.
-   A `retry-after` or `x-ratelimit-reset` delay that is longer than `max_cap` stops the
    retry, and the caller gets the response.
-   A redirect from HTTPS to HTTP needs `location_trusted: true`.
-   `config :http_client, retry_budget: true` adds a limit for the retries to one host.
    It is off by default. See `HTTPClient.RetryBudget`.
-   `delay: :exponent` repeats 5 times by default, not 30.
-   A 2xx body that does not decode, and too many redirects, return `{:error, error}`.
-   `HTTPClient.Error` has a `:kind` atom, for example `:timeout` or `:econnrefused`.

## Telemetry

HTTPClient uses Telemetry to provide the following events:

-   `[:http_client, :request, :start]` - Executed before sending a request.

    #### Measurements:

    -   `:system_time` - The system time

    #### Metadata:

    -   `:adapter` - The name of adapter impelementation.
    -   `:args` - The arguments passed in the request (url, headers, etc.).
    -   `:method` - The method used in the request.

-   `[:http_client, :request, :stop]` - Executed after a request is finished.

    #### Measurements:

    -   `:duration` - Duration to make the request.

    #### Metadata:

    -   `:adapter` - The name of adapter impelementation.
    -   `:args` - The arguments passed in the request (url, headers, etc.).
    -   `:method` - The method used in the request.
    -   `:status_code` - This value is optional. The response status code.
    -   `:error` - This value is optional. It includes any errors that occured while making the request.

See the `HTTPClient.Telemetry` module for details on specific events.

<!-- MDOC !-->

## Installation

Can be installed by adding `http_client` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:http_client, github: "ChannexIO/http_client"}
  ]
end
```
