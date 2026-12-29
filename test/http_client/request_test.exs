defmodule HTTPClientTest.RequestTest do
  use ExUnit.Case, async: true

  alias HTTPClient.Request
  alias HTTPClient.Response

  defmodule Adapter do
    @moduledoc false
    def perform_request(request) do
      {_next, request} = Request.send_to_sink(request, {:data, request.body})
      {request, Response.new(status: 200)}
    end
  end

  test "a step changes the request, and a wrapper runs around the steps after it" do
    steps = [
      first: &put_body(&1, "a"),
      twice: &twice/2,
      second: &put_body(&1, "b")
    ]

    request = %{Request.build(Adapter, :get, "http://host/") | steps: steps}

    assert {:ok, %Response{body: ["ab", "ab"]}} = Request.run(request)
  end

  test "a sink layer gets the parts and can change them" do
    request =
      Adapter
      |> Request.build(:get, "http://host/", body: "data")
      |> Request.push_sink([], &upcase_part/3)

    assert {request, %Response{status: 200}} = Adapter.perform_request(request)
    assert {["DATA"], %Request{sink: nil}} = Request.pop_sink(request)
  end

  defp put_body(request, text), do: %{request | body: request.body <> text}

  # Calls the rest of the chain two times with the same request, as a retry does.
  defp twice(request, next) do
    {_request, first} = collect(request, next)
    {request, second} = collect(request, next)
    {request, %{second | body: [first.body, second.body]}}
  end

  defp collect(request, next) do
    {request, response} =
      request
      |> Request.push_sink([], &keep_part/3)
      |> next.()

    {[body], request} = Request.pop_sink(request)
    {request, %{response | body: body}}
  end

  defp keep_part({:data, data}, state, sink), do: {:cont, [data | state], sink}

  defp upcase_part({:data, data}, state, sink) do
    {next, sink} = Request.forward(sink, {:data, String.upcase(data)})
    {next, [String.upcase(data) | state], sink}
  end
end
