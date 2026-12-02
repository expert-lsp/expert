defmodule Expert.Search.Indexer.Extractors.FunctionSpecTest do
  use Expert.Test.ExtractorCase

  def index(source) do
    do_index(source, fn entry -> entry.type == {:function, :spec} end)
  end

  describe "indexing spec heads" do
    test "creates a spec reference for a spec with arguments" do
      code = in_a_module("@spec run(integer()) :: atom()")

      {:ok, [entry], _} = index(code)

      assert entry.subject == "Parent.run/1"
      assert entry.type == {:function, :spec}
      assert entry.subtype == :reference
      assert "run(integer())" = extract(code, entry.range)
    end

    test "creates a spec reference for a zero-arity spec without parens" do
      code = in_a_module("@spec run :: atom()")

      {:ok, [entry], _} = index(code)

      assert entry.subject == "Parent.run/0"
      assert "run" = extract(code, entry.range)
    end

    test "creates a spec reference for a zero-arity spec with parens" do
      code = in_a_module("@spec run() :: atom()")

      {:ok, [entry], _} = index(code)

      assert entry.subject == "Parent.run/0"
      assert "run()" = extract(code, entry.range)
    end

    test "creates a spec reference for a spec with a when clause" do
      code = in_a_module("@spec run(a, b) :: a when a: integer(), b: atom()")

      {:ok, [entry], _} = index(code)

      assert entry.subject == "Parent.run/2"
      assert "run(a, b)" = extract(code, entry.range)
    end

    test "creates one reference per spec clause" do
      code =
        ~q"""
        @spec run(integer()) :: atom()
        @spec run(integer(), integer()) :: atom()
        """
        |> in_a_module()

      {:ok, entries, _} = index(code)

      assert Enum.map(entries, & &1.subject) == ["Parent.run/1", "Parent.run/2"]
    end

    test "resolves the spec to the innermost module" do
      code = ~q"""
      defmodule Parent do
        defmodule Child do
          @spec run(integer()) :: atom()
        end
      end
      """

      {:ok, [entry], _} = index(code)

      assert entry.subject == "Parent.Child.run/1"
    end

    test "does not index calls nested in the spec as spec references" do
      code = in_a_module("@spec run(Other.t()) :: Another.t()")

      {:ok, [entry], _} = index(code)

      assert entry.subject == "Parent.run/1"
    end

    test "does not index specs for types and callbacks" do
      code =
        ~q"""
        @type run() :: atom()
        @callback run(integer()) :: atom()
        @macrocallback run(integer()) :: atom()
        """
        |> in_a_module()

      assert {:ok, [], _} = index(code)
    end

    test "does not index specs with unquoted names" do
      code = in_a_module("@spec unquote(name)(integer()) :: atom()")

      assert {:ok, [], _} = index(code)
    end

    test "does not add calls or attribute references for the spec" do
      code = in_a_module("@spec run(integer()) :: atom()")

      {:ok, entries, _} = do_index(code, &(&1.subtype == :reference and &1.type != :module))

      assert Enum.map(entries, & &1.type) == [{:function, :spec}]
    end
  end
end
