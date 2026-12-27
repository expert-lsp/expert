defmodule Forge.Ast.AnalysisTest do
  use ExUnit.Case, async: true

  import Forge.Test.CursorSupport

  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Document

  defmodule Setup do
    defmacro helpers do
      quote do
        import Enum, only: [map: 2]

        alias Forge.Ast.AnalysisTest.Target.Layouts
      end
    end
  end

  defmodule EnumUse do
    defmacro __using__(_opts) do
      quote do
        import Enum, only: [map: 2]
      end
    end
  end

  defmodule Drops do
    defmacro options(_options), do: :ok

    defmacro keywords(options) do
      if Keyword.keyword?(options), do: :ok, else: raise(ArgumentError, "expected keywords")
    end

    defmacro block(_options, do: _block), do: :ok
  end

  describe "at_cursor/3" do
    test "only has the scopes around the cursor" do
      {position, document} =
        pop_cursor(
          """
          defmodule Example do
            alias Example.Outer

            def finished do
              alias Example.Finished
            end

            def current do
              alias Example.Current
              if true do
                |
          """,
          as: :document
        )

      {:ok, quoted} = Ast.cursor_fragment(document, position)
      analysis = Analysis.at_cursor(quoted, document, position)

      aliases = fn scopes ->
        for scope <- scopes, alias <- scope.aliases, uniq: true, do: alias.as
      end

      assert [:Current] in aliases.(Analysis.scopes_at(analysis, position))
      assert [:Outer] in aliases.(Analysis.scopes_at(analysis, position))

      assert [%{id: :global}, %{range: %{start: %{line: 1}}} | _] =
               analysis |> Analysis.scopes_at(position) |> Enum.reverse()

      refute [:Finished] in aliases.(analysis.scopes)
      assert [{:__cursor__, _, _} | _] = Ast.cursor_path(analysis, position)
    end
  end

  describe "cursor_env/2" do
    test "reads the imports and aliases that a macro adds" do
      env =
        cursor_env("""
        defmodule Example do
          require #{inspect(Setup)}
          #{inspect(Setup)}.helpers()
          map([], & &1)|
        end
        """)

      assert {Enum, "map", 2} in env.imports
      assert env.aliases[[:Layouts]] == Forge.Ast.AnalysisTest.Target.Layouts
    end

    test "applies an import that follows a macro" do
      env =
        cursor_env("""
        defmodule Example do
          use #{inspect(EnumUse)}
          import Enum, only: [filter: 2]
          |
        end
        """)

      assert {Enum, "filter", 2} in env.imports
      refute {Enum, "map", 2} in env.imports
    end

    test "reads the parameters and the variables bound before the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          def run(first, %{key: second}) do
            if third = first do
              |
              fourth = third
            end
          end
        end
        """)

      assert env.variables == ["first", "second", "third"]
    end

    test "reads the environment after a syntax error" do
      for error <- ["foo(bar", "foo)", "foo.", "x =", "[bar)", "end"] do
        env =
          cursor_env("""
          defmodule Example do
            alias Example.Layouts

            def broken do
              #{error}
            end

            def run(first) do
              second = first
              |
          """)

        assert env.function == {"run", 1}
        assert env.variables == ["first", "second"]
      end
    end

    test "leaves out the variables of the clauses and blocks before the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          def run(first) do
            if first do
              second = 1
            end

            case first do
              {:ok, third} -> third
              fourth -> |
            end
          end
        end
        """)

      assert env.variables == ["first", "fourth"]
    end

    test "reads the function around the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          def run(first) do
            |
          end
        end
        """)

      assert env.function == {"run", 1}
    end

    test "reads the variables of a pattern in its guard" do
      for clause <- [
            "case first do {:ok, second} when | -> second end",
            "fn {:ok, second} when sec|ond -> 1 end",
            "for {:ok, second} when | <- first, do: 1"
          ] do
        env =
          cursor_env("""
          defmodule Example do
            def run(first) do
              #{clause}
            end
          end
          """)

        assert "second" in env.variables
        assert env.function == {"run", 1}
      end
    end

    test "reads the variables of the pattern around the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          def run(first) do
            {second, |} = first
          end
        end
        """)

      assert env.variables == ["first", "second"]
    end

    test "reads each alias of a multiple alias" do
      env =
        cursor_env("""
        defmodule Example do
          alias Example.{First, Nested.Second}
          |
        end
        """)

      assert env.aliases[[:First]] == Example.First
      assert env.aliases[[:Second]] == Example.Nested.Second
    end

    test "reads the behaviours set by a macro of another module" do
      env =
        cursor_env("""
        defmodule Example do
          use GenServer
          def |
        end
        """)

      assert env.behaviours == [GenServer]
    end

    test "reads no function in the body of a module" do
      env =
        cursor_env("""
        defmodule Example do
          def run(first), do: first
          |
        end
        """)

      assert env.function == nil
    end

    test "reads the variables around a macro that drops its block" do
      env =
        cursor_env("""
        defmodule Example do
          require #{inspect(Drops)}

          def run(first) do
            #{inspect(Drops)}.block first do
              |
            end
          end
        end
        """)

      assert env.variables == ["first"]
    end

    test "reads the environment in front of a keyword and at the end of the document" do
      assert %{function: {"run", 0}} =
               cursor_env("defmodule Example do\n  def run, do: [na|me: 1]\nend\n")

      assert %{module: nil} = cursor_env("defmodule Example do\nend\n|")
    end

    test "reads only the code before the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          |
          use #{inspect(EnumUse)}
        end
        """)

      refute {Enum, "map", 2} in env.imports
    end

    test "reads only the enclosing function" do
      env =
        cursor_env("""
        defmodule Example do
          def foo do
            use #{inspect(EnumUse)}
          end

          def bar do
            |
          end
        end
        """)

      refute {Enum, "map", 2} in env.imports
    end

    test "reads the environment at a macro that drops the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          require #{inspect(Setup)}
          require #{inspect(Drops)}
          alias #{inspect(Drops)}
          #{inspect(Setup)}.helpers()

          def run do
            Drops.options(name: [nested: |])
          end
        end
        """)

      assert {Enum, "map", 2} in env.imports
      assert env.aliases[[:Drops]] == Drops
    end

    test "reads the environment at a macro that raises on the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          require #{inspect(Setup)}
          require #{inspect(Drops)}
          #{inspect(Setup)}.helpers()

          def run do
            #{inspect(Drops)}.keywords(|)
          end
        end
        """)

      assert {Enum, "map", 2} in env.imports
    end

    test "reads the environment at a macro that drops the block of the cursor" do
      env =
        cursor_env("""
        defmodule Example do
          require #{inspect(Drops)}

          def run do
            import Enum, only: [map: 2]

            #{inspect(Drops)}.block [] do
              import Enum, only: [filter: 2]
              filter(|)
            end
          end
        end
        """)

      assert {Enum, "map", 2} in env.imports
    end

    test "reads a document with syntax errors" do
      env =
        cursor_env("""
        defmodule Example do
          use #{inspect(EnumUse)}
          map([], |
        end
        """)

      assert {Enum, "map", 2} in env.imports
    end
  end

  defp cursor_env(source) do
    {position, document} = pop_cursor(source, as: :document)
    Analysis.cursor_env(document, position)
  end

  test "leaves out an import that has no end" do
    analysis =
      "file:///query.eex"
      |> Document.new("<% import My.Query, only: [from: 2] %>\n<%= from ", 1)
      |> Ast.analyze()

    assert Enum.flat_map(analysis.scopes, & &1.imports) == []
  end
end
