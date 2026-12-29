defmodule HTTPClient.Test do
  @moduledoc """
  Routes the requests of one test to a local server, so that tests can run async.

  A client usually reads its URL from the application config, and a config change applies
  to all tests. A route applies to the test process only:

      setup do
        stub = Ambush.open()
        HTTPClient.Test.route("https://api.ota.com", Ambush.url(stub))
        {:ok, stub: stub}
      end

  A request to that host from the test, or from a `Task` of the test, goes to the stub.
  Another process, such as a GenServer, needs `allow/2`. A route ends with its owner.

  The first `route/2` starts the route table. Before that, a request does one failed table
  lookup and nothing more, so production code has no cost and needs no config.
  """

  use GenServer

  @table :http_client_test_routes

  @doc """
  Sends each request of `owner` for the host of `url` to `target`. A path in `target`
  goes before the path of the request.
  """
  def route(owner \\ self(), url, target) when is_pid(owner) do
    GenServer.call(
      server(),
      {:put, owner, {:route, owner, origin(URI.parse(url))}, URI.parse(target)}
    )
  end

  @doc """
  Lets `pid` use the routes of `owner`.
  """
  def allow(owner \\ self(), pid) when is_pid(owner) and is_pid(pid) do
    GenServer.call(server(), {:put, owner, {:allow, pid}, owner})
  end

  @doc false
  def routes(owner) do
    GenServer.call(server(), :sync)
    :ets.match_object(@table, {{:route, owner, :_}, :_})
  end

  @doc false
  def rewrite(url) do
    if :ets.whereis(@table) == :undefined, do: url, else: rewrite_routed(url)
  end

  defp rewrite_routed(url) do
    uri = URI.parse(url)
    origin = origin(uri)

    case Enum.find_value(owners(), &lookup({:route, &1, origin})) do
      nil -> url
      target -> URI.to_string(merge(uri, target))
    end
  end

  defp owners do
    pids = [self() | Process.get(:"$callers", [])]
    pids ++ Enum.flat_map(pids, &List.wrap(lookup({:allow, &1})))
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  defp merge(uri, target) do
    path = String.trim_trailing(target.path || "", "/") <> (uri.path || "")
    %{uri | scheme: target.scheme, host: target.host, port: target.port, path: path}
  end

  defp origin(uri), do: {uri.scheme, uri.host, uri.port}

  defp server do
    case Supervisor.start_child(HTTPClient.Supervisor, __MODULE__) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @doc false
  def start_link(_options), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    {:ok, :ets.new(@table, [:named_table, :protected, read_concurrency: true])}
  end

  @impl true
  def handle_call({:put, owner, key, value}, _from, table) do
    Process.monitor(owner)
    :ets.insert(table, {key, value})
    {:reply, :ok, table}
  end

  def handle_call(:sync, _from, table), do: {:reply, :ok, table}

  @impl true
  def handle_info({:DOWN, _ref, :process, owner, _reason}, table) do
    :ets.match_delete(table, {{:route, owner, :_}, :_})
    :ets.match_delete(table, {{:allow, :_}, owner})
    {:noreply, table}
  end
end
