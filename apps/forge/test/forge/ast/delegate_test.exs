defmodule Forge.Ast.DelegateTest do
  use ExUnit.Case, async: true

  alias Forge.Ast.Delegate

  defp parse(source) do
    {:ok, ast} =
      Code.string_to_quoted(source,
        literal_encoder: &{:ok, {:__block__, &2, [&1]}},
        token_metadata: true,
        columns: true
      )

    Delegate.parse(ast)
  end

  describe "parse/1" do
    test "reads the name and arities" do
      assert {:ok, %Delegate{name: :run, arities: 1..2//1}} =
               parse("defdelegate run(a, b \\\\ 1), to: Other")
    end

    test "accepts options wrapped in brackets" do
      assert {:ok, %Delegate{options: [to: _, as: _]}} =
               parse("defdelegate run(a), [to: Other, as: :go]")
    end

    test "rejects a defdelegate without options" do
      assert :error = parse("defdelegate run(a), []")
    end

    test "rejects other nodes" do
      assert :error = parse("def run(a), do: a")
    end
  end

  describe "target_name/1" do
    test "defaults to the delegating name" do
      assert {:ok, delegate} = parse("defdelegate run(a), to: Other")
      assert Delegate.target_name(delegate) == :run
    end

    test "uses the as option" do
      assert {:ok, delegate} = parse("defdelegate run(a), to: Other, as: :go")
      assert Delegate.target_name(delegate) == :go
    end
  end

  describe "fetch_target_segments/1" do
    test "returns the segments of an aliased module" do
      assert {:ok, delegate} = parse("defdelegate run(a), to: Some.Other")
      assert {:ok, [:Some, :Other]} = Delegate.fetch_target_segments(delegate)
    end

    test "fails for a module that is not an alias" do
      assert {:ok, delegate} = parse("defdelegate run(a), to: :erlang")
      assert :error = Delegate.fetch_target_segments(delegate)
    end
  end
end
