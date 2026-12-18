defmodule Forge.ResultTest do
  use ExUnit.Case, async: true

  alias Forge.Result

  doctest Forge.Result

  describe "map_ok/2" do
    test "returns mapped values in order" do
      assert {:ok, [1, 2, 3]} = Result.map_ok([1, 2, 3], &{:ok, &1})
    end

    test "returns empty list for empty enumerable" do
      assert {:ok, []} = Result.map_ok([], &{:ok, &1})
    end

    test "returns the first error unchanged" do
      fun = fn
        n when n >= 2 -> {:error, {:bad, n}}
        n -> {:ok, n}
      end

      assert {:error, {:bad, 2}} = Result.map_ok([1, 2, 3], fun)
    end

    test "stops visiting elements after the first error" do
      test_pid = self()

      fun = fn n ->
        send(test_pid, {:visited, n})
        if n == 2, do: {:error, :boom}, else: {:ok, n}
      end

      assert {:error, :boom} = Result.map_ok([1, 2, 3], fun)
      assert_received {:visited, 1}
      assert_received {:visited, 2}
      refute_received {:visited, 3}
    end

    test "works with non-list enumerables" do
      assert {:ok, [1, 2, 3]} = Result.map_ok(1..3, &{:ok, &1})
    end

    test "raises when the function returns an unexpected value" do
      assert_raise CaseClauseError, fn -> Result.map_ok([1], fn _ -> :error end) end
    end
  end
end
