defmodule Forge.Ast.FunctionHeadTest do
  use ExUnit.Case, async: true

  alias Forge.Ast.FunctionHead

  defp head(source) do
    {:ok, {_definition, _, [head | _]}} = Code.string_to_quoted("def #{source}")
    head
  end

  describe "parse/1" do
    test "returns a single arity for a head without defaults" do
      assert {:ok, :run, 2..2//1} = FunctionHead.parse(head("run(a, b)"))
    end

    test "returns arity zero for a head without parentheses" do
      assert {:ok, :run, 0..0//1} = FunctionHead.parse(head("run"))
    end

    test "returns the range of arities a default argument adds" do
      assert {:ok, :run, 1..3//1} = FunctionHead.parse(head("run(a, b \\\\ 1, c \\\\ 2)"))
    end

    test "looks through guards" do
      assert {:ok, :run, 1..2//1} = FunctionHead.parse(head("run(a, b \\\\ 1) when is_atom(a)"))
    end

    test "rejects heads without an atom name" do
      assert :error = FunctionHead.parse(head("unquote(name)(a)"))
    end
  end
end
