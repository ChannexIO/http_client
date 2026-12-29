defmodule HTTPClientTest.AdapterTest do
  # The telemetry handlers are global, so the requests of other tests must not run in parallel.
  use ExUnit.Case, async: false

  alias HTTPClient.Adapter
  alias HTTPClient.Response

  defmodule DirectClient do
    use HTTPClient, adapter: :finch
  end

  defmodule StepsClient do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  describe "set/1" do
    test "returns the adapter module with the default pipeline" do
      assert Adapter.set([]) == HTTPClient.Adapters.HTTPoison
      assert Adapter.set(adapter: :finch) == HTTPClient.Adapters.Finch
      assert Adapter.set(adapter: :finch, pipeline: :legacy) == HTTPClient.Adapters.Finch
    end

    test "tags the adapter module with pipeline: :steps" do
      assert Adapter.set(pipeline: :steps) == {:steps, HTTPClient.Adapters.HTTPoison}
      assert Adapter.set(adapter: :finch, pipeline: :steps) == {:steps, HTTPClient.Adapters.Finch}
    end

    test "raises on a :pipeline value that is not known, and on the old :steps option" do
      assert_raise ArgumentError, ~r/invalid value for :pipeline option/, fn ->
        Adapter.set(pipeline: true)
      end

      assert_raise ArgumentError, ~r/unknown options \[:steps\]/, fn ->
        Adapter.set(steps: true)
      end
    end
  end

  describe "one application with both kinds of client" do
    setup do
      ambush = Ambush.open()
      Ambush.expect(ambush, "GET", "/", &send_json/1)
      {:ok, url: "http://localhost:#{ambush.port}/"}
    end

    test "only the steps client decodes the body", %{url: url} do
      assert {:ok, %Response{body: ~s({"a":1})}} = DirectClient.get(url, [], [])
      assert {:ok, %Response{body: %{"a" => 1}}} = StepsClient.get(url, [], [])
    end
  end

  defp send_json(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, ~s({"a":1}))
  end
end
