defmodule HTTPClientTest.LibrariesTest do
  # The tests change the application configuration and send requests.
  use ExUnit.Case, async: false

  alias HTTPClient.Error
  alias HTTPClient.Response

  defmodule Client do
    use HTTPClient, adapter: :finch, pipeline: :steps
  end

  defmodule UpcaseJSON do
    @moduledoc false
    def encode_to_iodata!(data), do: data |> Jason.encode!() |> String.upcase()
    def decode!(body), do: %{"decoded_by" => __MODULE__, "body" => body}
  end

  defmodule FakeZstd do
    @moduledoc false
    def decompress("packed"), do: ["pla", "in"]
  end

  setup do
    ambush = Ambush.open()
    {:ok, ambush: ambush, url: "http://localhost:#{ambush.port}/"}
  end

  test "the default libraries are Jason and :zstd" do
    assert HTTPClient.json_library() == Jason
    assert HTTPClient.zstd_library() == :zstd
  end

  test "the configured JSON library encodes and decodes", %{ambush: ambush, url: url} do
    put_env(:json_library, UpcaseJSON)
    Ambush.expect(ambush, "POST", "/", &send_body(&1, "content-type", "application/json", "{}"))

    assert {:ok, %Response{body: body}} = Client.post(url, {:json, %{a: "b"}}, [], [])
    assert body == %{"decoded_by" => UpcaseJSON, "body" => "{}"}
    assert [%{body: ~s({"A":"B"})}] = Ambush.requests(ambush)
  end

  if Code.ensure_loaded?(JSON) do
    test "the JSON module of Elixir works as the library", %{ambush: ambush, url: url} do
      put_env(:json_library, JSON)

      Ambush.expect(
        ambush,
        "POST",
        "/",
        &send_body(&1, "content-type", "application/json", "[1]")
      )

      assert {:ok, %Response{body: [1]}} = Client.post(url, {:json, %{a: 1}}, [], [])
      assert [%{body: ~s({"a":1})}] = Ambush.requests(ambush)
      assert JSON.encode!(%Error{reason: "lost", kind: :closed}) == ~s({"reason":"lost"})
    end
  end

  test "the configured zstd library decompresses", %{ambush: ambush, url: url} do
    put_env(:zstd_library, FakeZstd)
    Ambush.expect(ambush, "GET", "/", &send_body(&1, "content-encoding", "zstd", "packed"))

    assert {:ok, %Response{body: "plain"}} = Client.get(url, [], [])
  end

  test "a zstd body with no library gives a decode error", %{ambush: ambush, url: url} do
    put_env(:zstd_library, NoSuchZstd)
    Ambush.expect(ambush, "GET", "/", &send_body(&1, "content-encoding", "zstd", "packed"))

    assert {:error, %Error{kind: :decode, reason: reason}} = Client.get(url, [], [])
    assert reason =~ "no zstd library"
  end

  defp put_env(key, value) do
    Application.put_env(:http_client, key, value)
    on_exit(fn -> Application.delete_env(:http_client, key) end)
  end

  defp send_body(conn, header, value, body) do
    conn
    |> Plug.Conn.put_resp_header(header, value)
    |> Plug.Conn.send_resp(200, body)
  end
end
