defmodule HTTPClientTest.ProxyTest do
  # The proxy of the adapter without steps is in the application config.
  use ExUnit.Case, async: false

  alias HTTPClient.Adapters.Finch.Config
  alias HTTPClient.Error
  alias HTTPClientTest.Sleeper

  defmodule Client do
    use HTTPClient, adapter: :finch
  end

  @refusal "HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\n\r\n"

  describe "the Finch adapter without steps" do
    test "repeats a request that the proxy refuses" do
      # The third connection closes with no answer, which is not a refusal of the proxy.
      start_proxy([@refusal, @refusal, ""])

      assert {:error, %Error{reason: reason}} =
               Client.post("https://example.invalid/", "x", [], [])

      refute reason == :proxy_error
      assert connections() == 3
    end

    test "gives :proxy_error after five repeats" do
      start_proxy(List.duplicate(@refusal, 6))

      assert Client.get("https://example.invalid/", [], []) ==
               {:error, %Error{reason: :proxy_error, kind: :proxy}}

      assert connections() == 6
      assert Sleeper.delays() == [0, 1_000, 2_000, 3_000, 4_000]
    end
  end

  # The port is text, as an application reads it from an environment variable.
  defp start_proxy(answers) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()
    start_supervised!({Task, fn -> Enum.each(answers, &answer(listener, &1, test)) end})

    proxy = %{scheme: :http, address: "127.0.0.1", port: "#{port}", opts: []}
    Application.put_env(:http_client, :proxy, proxy)
    on_exit(fn -> Application.delete_env(:http_client, :proxy) end)
    Enum.each(Config.children(), &start_supervised!/1)
  end

  defp answer(listener, answer, test) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, "CONNECT example.invalid:443" <> _headers} = :gen_tcp.recv(socket, 0)
    send(test, :connection)
    :ok = :gen_tcp.send(socket, answer)
    :gen_tcp.close(socket)
  end

  defp connections do
    receive do
      :connection -> 1 + connections()
    after
      0 -> 0
    end
  end
end
