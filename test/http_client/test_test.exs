defmodule HTTPClientTest.TestTest do
  # Not async: the telemetry test of the old path fails on the requests of other tests.
  use ExUnit.Case, async: false

  alias HTTPClient.Response

  @host "https://api.ota.invalid"

  defmodule DirectClient do
    use HTTPClient, adapter: :finch
  end

  defmodule StepsClient do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  defmodule DefaultClient do
    use HTTPClient
  end

  test "a route sends the requests of the test to the local server" do
    stub = open("one")
    HTTPClient.Test.route(@host, Ambush.url(stub, "/v1"))

    for client <- [DirectClient, StepsClient, DefaultClient] do
      assert {:ok, %Response{body: "one"}} = client.get(@host <> "/rooms?a=1", [], [])
    end

    assert [%{path: "/v1/rooms", query: "a=1"} | _] = Ambush.requests(stub)
  end

  test "each process has its own route for the same host" do
    results =
      ["one", "two", "three"]
      |> Enum.map(&Ambush.url(open(&1)))
      |> Enum.map(&Task.async(fn -> isolated_request(&1) end))
      |> Task.await_many()

    assert results == ["one", "two", "three"]
  end

  test "a task of the test uses the route of the test" do
    HTTPClient.Test.route(@host, Ambush.url(open("one")))

    assert {:ok, %Response{body: "one"}} =
             Task.await(Task.async(fn -> StepsClient.get(@host, [], []) end))
  end

  test "another process needs allow/1" do
    HTTPClient.Test.route(@host, Ambush.url(open("one")))
    parent = self()

    pid =
      spawn(fn ->
        receive(do: (:go -> send(parent, StepsClient.get(@host, [], retry: false))))
      end)

    HTTPClient.Test.allow(pid)
    send(pid, :go)

    assert_receive {:ok, %Response{body: "one"}}, 1_000
  end

  test "a route ends with its owner, and other hosts stay as they are" do
    stub = open("one")
    owner = spawn(fn -> receive(do: (:stop -> :ok)) end)
    ref = Process.monitor(owner)
    HTTPClient.Test.route(owner, @host, Ambush.url(stub))
    HTTPClient.Test.allow(owner, self())
    assert {:ok, %Response{body: "one"}} = StepsClient.get(@host, [], [])

    send(owner, :stop)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert routes_end?(owner)

    assert HTTPClient.Test.rewrite("https://other.invalid/x") == "https://other.invalid/x"
  end

  # The route server gets its own exit message of the owner, possibly after the test.
  defp routes_end?(owner) do
    Enum.any?(1..50, fn _ ->
      HTTPClient.Test.routes(owner) == [] or Process.sleep(10) != :ok
    end)
  end

  defp isolated_request(target) do
    HTTPClient.Test.route(@host, target)
    {:ok, %Response{body: body}} = StepsClient.get(@host, [], [])
    body
  end

  defp open(body) do
    stub = Ambush.open()
    Ambush.stub(stub, "GET", "/", &Plug.Conn.send_resp(&1, 200, body))
    Ambush.stub(stub, "GET", "/v1/rooms", &Plug.Conn.send_resp(&1, 200, body))
    stub
  end
end
