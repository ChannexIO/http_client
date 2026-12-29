defmodule HTTPClientTest.LogAssertions do
  @moduledoc """
  Log assertions. A test that logs wraps the call, so that the test output stays clean.
  """

  import ExUnit.Assertions
  import ExUnit.CaptureLog

  @doc """
  Runs `fun`, asserts its captured log matches `expected_log`, and returns the
  result of `fun`.
  """
  def assert_log(expected_log, fun) when is_function(fun, 0) do
    {result, log} = with_log(fun)
    assert log =~ expected_log
    result
  end

  @doc """
  Runs `fun`, asserts its captured log does not match `unexpected_log`, and returns the
  result of `fun`.
  """
  def refute_log(unexpected_log, fun) when is_function(fun, 0) do
    {result, log} = with_log(fun)
    refute log =~ unexpected_log
    result
  end
end
