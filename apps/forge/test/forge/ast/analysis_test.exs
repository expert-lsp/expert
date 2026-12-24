defmodule Forge.Ast.AnalysisTest do
  use ExUnit.Case, async: true

  import Forge.Test.CursorSupport

  alias Forge.Ast.Analysis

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
end
