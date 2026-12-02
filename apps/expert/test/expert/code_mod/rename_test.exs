defmodule Expert.CodeMod.RenameTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.CodeSigil
  import Forge.Test.CursorSupport
  import Forge.Test.Fixtures

  alias Engine.CodeMod.Rename
  alias Expert.Search.Indexer.Source
  alias Forge.Document

  setup do
    project = project()
    Engine.set_project(project)

    start_supervised!({Document.Store, derive: [analysis: &Forge.Ast.analyze/1]})
    start_supervised!(Engine.Dispatch)
    start_supervised!(Engine.ApplicationCache)

    {:ok, store} = Agent.start_link(fn -> [] end)

    patch(Engine.ManagerApi, :search_store_exact, fn ^project, subject, constraints ->
      {:ok, query_entries(store, subject, constraints, :exact)}
    end)

    patch(Engine.ManagerApi, :search_store_prefix, fn ^project, prefix, constraints ->
      {:ok, query_entries(store, prefix, constraints, :prefix)}
    end)

    {:ok, project: project, store: store}
  end

  describe "prepare/2 function" do
    test "returns function name at defp definition", context do
      {:ok, result, _} =
        ~q[
        defmodule MyApp.Users do
          defp |helper do
            :ok
          end
        end
      ]
        |> prepare(context)

      assert result == "helper"
    end

    test "returns function name at defp definition with args", context do
      {:ok, result, _} =
        ~q[
        defmodule MyApp.Users do
          defp |helper(x), do: x
        end
      ]
        |> prepare(context)

      assert result == "helper"
    end

    test "returns function name at function call", context do
      {:ok, result, _} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
        |> prepare(context)

      assert result == "helper"
    end

    test "returns nil for external module functions without a workspace definition", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
          def run(items), do: Enum.|map(items, & &1)
        end
      ]
               |> prepare(context)
    end

    test "returns nil for variables", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
          def run do
            |x = 1
          end
        end
      ]
               |> prepare(context)
    end

    test "returns nil for whitespace inside a function body", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
          def run do
            |
            :ok
          end
        end
      ]
               |> prepare(context)
    end

    test "returns nil inside a comment", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
          # this is a |comment
          def run, do: :ok
        end
      ]
               |> prepare(context)
    end

    test "returns nil inside a string literal", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
          def run, do: "hel|lo world"
        end
      ]
               |> prepare(context)
    end

    test "returns nil on an operator with no surround context", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
          def run, do: 1 |+ 2
        end
      ]
               |> prepare(context)
    end
  end

  describe "rename/4 function" do
    test "renames private function at definition", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: helper()

          defp |helper do
            :ok
          end
        end
      ]
        |> rename("do_work", context)

      assert result =~ "do_work()"
      assert result =~ "defp do_work do"
      refute result =~ "helper"
    end

    test "renames private function at zero-arg definition", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: helper()

          defp |helper do
            helper()
            :ok
          end
        end
      ]
        |> rename("do_work", context)

      assert result =~ "do_work()"
      assert result =~ "defp do_work do"
      refute result =~ "helper"
    end

    test "renames private function at call site", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper do
            :ok
          end
        end
      ]
        |> rename("do_work", context)

      assert result =~ "do_work()"
      assert result =~ "defp do_work do"
      refute result =~ "helper"
    end

    test "renames function with multiple clauses", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |process(:a)

          defp process(:a), do: 1
          defp process(:b), do: 2
        end
      ]
        |> rename("handle", context)

      assert result =~ "handle(:a)"
      assert result =~ "defp handle(:a)"
      assert result =~ "defp handle(:b)"
      refute result =~ "process"
    end

    test "renames function with matching arity only", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1, 2)

          defp helper(a, b), do: a + b
          defp helper(a, b, c), do: a + b + c
        end
      ]
        |> rename("compute", context)

      assert result =~ "compute(1, 2)"
      assert result =~ "defp compute(a, b)"
      assert result =~ "defp helper(a, b, c)"
    end

    test "renames all arities backed by the same default-argument definition", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1) + helper(1, 2)

          defp helper(a, b \\ 0), do: a + b
        end
      ]
        |> rename("compute", context)

      assert result =~ "compute(1) + compute(1, 2)"
      assert result =~ ~q[defp compute(a, b \\ 0)]
      refute result =~ "helper"
      refute result =~ "computee"
    end

    test "does not affect functions in other modules", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end

        defmodule MyApp.Other do
          defp helper, do: :other
        end
      ]
        |> rename("do_work", context)

      assert result =~ "defp do_work"
      assert result =~ "defmodule MyApp.Other do\n  defp helper"
    end

    test "renames piped function calls", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run(data), do: data |> |transform()

          defp transform(data), do: data
        end
      ]
        |> rename("process", context)

      assert result =~ "|> process()"
      assert result =~ "defp process(data)"
      refute result =~ "transform"
    end

    test "does not rename arity-10 function when renaming arity-1 function", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run do
            |helper(1)
            helper(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)
          end

          defp helper(a), do: a
          defp helper(a, b, c, d, e, f, g, h, i, j), do: {a, b, c, d, e, f, g, h, i, j}
        end
      ]
        |> rename("compute", context)

      assert result =~ "compute(1)\n"
      assert result =~ "defp compute(a),"
      assert result =~ "helper(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)"
      assert result =~ "defp helper(a, b, c, d, e, f, g, h, i, j)"
    end

    test "renames function with bang in name", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |save!(1)

          defp save!(x), do: x
        end
      ]
        |> rename("persist!", context)

      assert result =~ "persist!(1)"
      assert result =~ "defp persist!(x)"
      refute result =~ "save!"
    end

    test "renames function with question mark in name", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |valid?(1)

          defp valid?(x), do: x > 0
        end
      ]
        |> rename("ok?", context)

      assert result =~ "ok?(1)"
      assert result =~ "defp ok?(x)"
      refute result =~ "valid?"
    end

    test "does not rename a different function whose name starts with the target name", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: |fun() + fun_other()

          defp fun, do: 1
          defp fun_other, do: 2
        end
      ]
        |> rename("compute", context)

      assert result =~ "compute() + fun_other()"
      assert result =~ "defp compute,"
      assert result =~ "defp fun_other,"
    end

    test "renames correctly when a sibling identifier starting with the same prefix appears earlier on the line",
         context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run, do: fun_other() + |fun()

          defp fun, do: 1
          defp fun_other, do: 2
        end
      ]
        |> rename("compute", context)

      assert result =~ "fun_other() + compute()"
      assert result =~ "defp compute,"
      assert result =~ "defp fun_other,"
    end

    test "does not corrupt a similar-prefix call inside the def body when renaming the def",
         context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def fun_min, do: 0

          def |fun(x), do: MyApp.Users.fun_min() + x
        end
      ]
        |> rename("compute", context)

      assert result =~ "def compute(x), do: MyApp.Users.fun_min() + x"
      assert result =~ "def fun_min,"
      refute result =~ "compute_min"
    end

    test "renames public function that has no callers", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |run, do: :ok
        end
      ]
        |> rename("execute", context)

      assert result =~ "def execute, do: :ok"
      refute result =~ "run"
    end

    test "renames function with guarded definition head", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run(x), do: helper(x)

          defp |helper(x) when is_integer(x), do: x
          defp helper(x) when is_binary(x), do: x
        end
      ]
        |> rename("do_work", context)

      assert result =~ "do: do_work(x)"
      assert result =~ "defp do_work(x) when is_integer(x)"
      assert result =~ "defp do_work(x) when is_binary(x)"
      refute result =~ "helper"
    end

    test "renames local function capture", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def run(items), do: Enum.map(items, &helper/1)

          defp |helper(x), do: x
        end
      ]
        |> rename("do_work", context)

      assert result =~ "&do_work/1"
      assert result =~ "defp do_work(x)"
      refute result =~ "helper"
    end

    test "renames remote function capture", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |helper(x), do: x
        end

        defmodule MyApp.Caller do
          def run(items), do: Enum.map(items, &MyApp.Users.helper/1)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "&MyApp.Users.do_work/1"
      assert result =~ "def do_work(x)"
      refute result =~ "helper"
    end

    test "renames remote call through an alias", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |helper(x), do: x
        end

        defmodule MyApp.Caller do
          alias MyApp.Users, as: U

          def run(x), do: U.helper(x) + MyApp.Users.helper(x)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "U.do_work(x) + MyApp.Users.do_work(x)"
      assert result =~ "def do_work(x)"
      refute result =~ "helper"
    end

    test "renames remote call at the call site", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def helper(x), do: x
        end

        defmodule MyApp.Caller do
          def run(x), do: MyApp.Users.|helper(x)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "MyApp.Users.do_work(x)"
      assert result =~ "def do_work(x)"
      refute result =~ "helper"
    end
  end

  describe "rename/4 defdelegate targets" do
    test "adds an as option when the delegated function is renamed", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate bar(x), to: MyApp.Other
        end
      ]
        |> rename("new_name", context)

      assert result =~ "def new_name(x), do: x"
      assert result =~ "defdelegate bar(x), to: MyApp.Other, as: :new_name"
    end

    test "adds an as option after existing options", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate bar(x), to: MyApp.Other, append: true
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate bar(x), to: MyApp.Other, append: true, as: :new_name"
    end

    test "adds an as option to a delegate with parentheses", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate(bar(x), to: MyApp.Other)
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate(bar(x), to: MyApp.Other, as: :new_name)"
    end

    test "adds an as option to a multiline delegate", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate bar(x),
            to: MyApp.Other
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate bar(x),\n    to: MyApp.Other, as: :new_name"
    end

    test "rewrites an existing as option", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate baz(x), to: MyApp.Other, as: :bar
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate baz(x), to: MyApp.Other, as: :new_name"
      assert result =~ "def new_name(x), do: x"
    end

    test "rewrites an as option placed before the to option", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate baz(x), as: :bar, to: MyApp.Other
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate baz(x), as: :new_name, to: MyApp.Other"
    end

    test "rewrites an as option that holds a name ending in a question mark", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |valid?(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate ok?(x), to: MyApp.Other, as: :valid?
        end
      ]
        |> rename("good?", context)

      assert result =~ "defdelegate ok?(x), to: MyApp.Other, as: :good?"
    end

    test "leaves the callers of the delegate untouched", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate bar(x), to: MyApp.Other
        end

        defmodule MyApp.Caller do
          def run(x), do: MyApp.Mod.bar(x)
        end
      ]
        |> rename("new_name", context)

      assert result =~ "MyApp.Mod.bar(x)"
      assert result =~ "as: :new_name"
    end

    test "adds an as option to every delegate of the renamed function", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
        end

        defmodule MyApp.First do
          defdelegate bar(x), to: MyApp.Other
        end

        defmodule MyApp.Second do
          defdelegate bar(x), to: MyApp.Other, as: :bar
        end
      ]
        |> rename("new_name", context)

      assert result =~
               "defmodule MyApp.First do\n  defdelegate bar(x), to: MyApp.Other, as: :new_name"

      assert result =~
               "defmodule MyApp.Second do\n  defdelegate bar(x), to: MyApp.Other, as: :new_name"
    end

    test "does not touch delegates of other arities", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def |bar(x), do: x
          def bar(x, y), do: x + y
        end

        defmodule MyApp.Mod do
          defdelegate bar(x, y), to: MyApp.Other
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate bar(x, y), to: MyApp.Other\n"
      refute result =~ "as:"
    end
  end

  describe "rename/4 defdelegate heads" do
    test "adds an as option with the old name when the delegate is renamed", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate |bar(x), to: MyApp.Other
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate new_name(x), to: MyApp.Other, as: :bar"
      assert result =~ "def bar(x), do: x"
    end

    test "renames the callers of the delegate", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate |bar(x), to: MyApp.Other
          def run(x), do: bar(x)
        end

        defmodule MyApp.Caller do
          def run(x), do: MyApp.Mod.bar(x)
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate new_name(x), to: MyApp.Other, as: :bar"
      assert result =~ "def run(x), do: new_name(x)"
      assert result =~ "def run(x), do: MyApp.Mod.new_name(x)"
      assert result =~ "def bar(x), do: x"
    end

    test "keeps an existing as option", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate |baz(x), to: MyApp.Other, as: :bar
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate new_name(x), to: MyApp.Other, as: :bar"
    end

    test "adds the as option after other options", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate |bar(x), to: MyApp.Other, append: true
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate new_name(x), to: MyApp.Other, append: true, as: :bar"
    end

    test "adds the as option when renaming a delegate from a call site", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Other do
          def bar(x), do: x
        end

        defmodule MyApp.Mod do
          defdelegate bar(x), to: MyApp.Other
        end

        defmodule MyApp.Caller do
          def run(x), do: MyApp.Mod.|bar(x)
        end
      ]
        |> rename("new_name", context)

      assert result =~ "defdelegate new_name(x), to: MyApp.Other, as: :bar"
      assert result =~ "MyApp.Mod.new_name(x)"
    end
  end

  describe "rename/4 specs" do
    test "renames the function name in its spec", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper(integer()) :: integer()
          def |helper(x), do: x
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@spec do_work(integer()) :: integer()"
      assert result =~ "def do_work(x)"
      refute result =~ "helper"
    end

    test "renames the function name in a spec when renaming from a call site", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper(integer()) :: integer()
          def helper(x), do: x

          def run, do: |helper(1)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@spec do_work(integer()) :: integer()"
      refute result =~ "helper"
    end

    test "renames a spec with a when clause", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper(a) :: a when a: integer()
          def |helper(x), do: x
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@spec do_work(a) :: a when a: integer()"
    end

    test "renames a zero-arity spec", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper :: :ok
          def |helper, do: :ok
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@spec do_work :: :ok"
    end

    test "renames only the specs of the matching arity", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper(integer()) :: integer()
          def |helper(x), do: x

          @spec helper(integer(), integer()) :: integer()
          def helper(x, y), do: x + y
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@spec do_work(integer()) :: integer()"
      assert result =~ "@spec helper(integer(), integer()) :: integer()"
    end

    test "renames every spec of a function with default arguments", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper(integer()) :: integer()
          @spec helper(integer(), integer()) :: integer()
          def |helper(x, y \\ 0), do: x + y
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@spec do_work(integer()) :: integer()"
      assert result =~ "@spec do_work(integer(), integer()) :: integer()"
      refute result =~ "helper"
    end

    test "does not rename the spec of a function with the same name in another module",
         context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @spec helper(integer()) :: integer()
          def |helper(x), do: x
        end

        defmodule MyApp.Other do
          @spec helper(integer()) :: integer()
          def helper(x), do: x
        end
      ]
        |> rename("do_work", context)

      assert result =~ "defmodule MyApp.Other do\n  @spec helper(integer())"
    end

    test "does not rename names inside types of a spec", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          @type helper() :: integer()

          @spec helper(helper()) :: helper()
          def |helper(x), do: x
        end
      ]
        |> rename("do_work", context)

      assert result =~ "@type helper() :: integer()"
      assert result =~ "@spec do_work(helper()) :: helper()"
    end
  end

  describe "rename/4 imports" do
    test "renames the function in an only list", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |helper(x), do: x
            def other(x), do: x
          end

          defmodule MyApp.User do
            import MyApp.Helpers, only: [helper: 1, other: 1]
          end
        """
        |> rename("do_work", context)

      assert result =~ "import MyApp.Helpers, only: [do_work: 1, other: 1]"
      assert result =~ "def do_work(x)"
    end

    test "renames the function in an except list", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |helper(x), do: x
          end

          defmodule MyApp.User do
            import MyApp.Helpers, except: [helper: 1]
          end
        """
        |> rename("do_work", context)

      assert result =~ "import MyApp.Helpers, except: [do_work: 1]"
    end

    test "renames only the entry of the matching arity", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |helper(x), do: x
            def helper(x, y), do: x + y
          end

          defmodule MyApp.User do
            import MyApp.Helpers, only: [helper: 1, helper: 2]
          end
        """
        |> rename("do_work", context)

      assert result =~ "only: [do_work: 1, helper: 2]"
    end

    test "renames a function whose name ends in a question mark", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |valid?(x), do: x
            def other(x), do: x
          end

          defmodule MyApp.User do
            import MyApp.Helpers, only: [other: 1, valid?: 1]
          end
        """
        |> rename("ok?", context)

      assert result =~ "only: [other: 1, ok?: 1]"
    end

    test "renames a function whose name ends in a bang", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |save!(x), do: x
          end

          defmodule MyApp.User do
            import MyApp.Helpers, only: [save!: 1]
          end
        """
        |> rename("persist", context)

      assert result =~ "only: [persist: 1]"
    end

    test "renames the function in an import through an alias", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |helper(x), do: x
          end

          defmodule MyApp.User do
            alias MyApp.Helpers, as: H
            import H, only: [helper: 1]
          end
        """
        |> rename("do_work", context)

      assert result =~ "import H, only: [do_work: 1]"
    end

    test "does not rename imports of another module", context do
      {:ok, result} =
        ~q"""
          defmodule MyApp.Helpers do
            def |helper(x), do: x
          end

          defmodule MyApp.User do
            import MyApp.Other, only: [helper: 1]
          end
        """
        |> rename("do_work", context)

      assert result =~ "import MyApp.Other, only: [helper: 1]"
    end
  end

  describe "rename/4 __MODULE__ calls" do
    test "renames calls made through __MODULE__", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |helper(x), do: x

          def run(x), do: __MODULE__.helper(x)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "__MODULE__.do_work(x)"
      assert result =~ "def do_work(x)"
      refute result =~ "helper"
    end

    test "renames captures made through __MODULE__", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |helper(x), do: x

          def run(items), do: Enum.map(items, &__MODULE__.helper/1)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "&__MODULE__.do_work/1"
      refute result =~ "helper"
    end

    test "renames piped calls made through __MODULE__", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |helper(x, y), do: x + y

          def run(x), do: x |> __MODULE__.helper(1)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "|> __MODULE__.do_work(1)"
    end

    test "renames a __MODULE__ call from the call site", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def helper(x), do: x

          def run(x), do: __MODULE__.|helper(x)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "__MODULE__.do_work(x)"
      assert result =~ "def do_work(x)"
    end

    test "does not rename __MODULE__ calls of another module", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          def |helper(x), do: x
        end

        defmodule MyApp.Other do
          def helper(x), do: x
          def run(x), do: __MODULE__.helper(x)
        end
      ]
        |> rename("do_work", context)

      assert result =~ "def run(x), do: __MODULE__.helper(x)"
    end
  end

  describe "rename/4 name validation" do
    for invalid_name <- [
          "Foo",
          "1x",
          "do",
          "end",
          "true",
          "nil",
          "when",
          "foo bar",
          "foo=",
          "",
          " foo",
          "foo ",
          "Foo.bar",
          "foo()",
          "_"
        ] do
      test "returns invalid_name error for #{inspect(invalid_name)}", context do
        assert {:error, {:invalid_name, unquote(invalid_name)}} =
                 ~q[
          defmodule MyApp.Users do
            def run, do: |helper()

            defp helper, do: :ok
          end
        ]
                 |> rename(unquote(invalid_name), context)
      end
    end

    for valid_name <- ["_helper", "ok?", "go!", "h2"] do
      test "accepts #{inspect(valid_name)} as a new name", context do
        assert {:ok, result} =
                 ~q[
          defmodule MyApp.Users do
            def run, do: |helper()

            defp helper, do: :ok
          end
        ]
                 |> rename(unquote(valid_name), context)

        assert result =~ "defp #{unquote(valid_name)},"
      end
    end

    test "validates the name before resolving the entity", context do
      assert {:error, {:invalid_name, "Foo"}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |x
        end
      ]
               |> rename("Foo", context)
    end
  end

  describe "rename/4 stale references" do
    test "returns stale_reference error when the document shifted since indexing", context do
      code = ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]

      {position, code} = pop_cursor(code)
      {:ok, document, analysis} = index(code, context)
      shift_document(document, "# padding\n\n")

      assert {:error, {:stale_reference, path, %Document.Range{} = range}} =
               Rename.rename(analysis, position, "do_work", nil)

      assert path == document.path
      assert range.start.line == 2
    end

    test "returns stale_reference error when the function was renamed since indexing", context do
      code = ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]

      {position, code} = pop_cursor(code)
      {:ok, document, analysis} = index(code, context)
      replace_document(document, String.replace(code, "helper", "assist"))

      assert {:error, {:stale_reference, _path, %Document.Range{}}} =
               Rename.rename(analysis, position, "do_work", nil)
    end
  end

  # Helpers

  defp prepare(code, context) do
    with {position, code} <- pop_cursor(code),
         {:ok, _document, analysis} <- index(code, context) do
      Rename.prepare(analysis, position)
    end
  end

  defp rename(code, new_name, context) do
    with {position, code} <- pop_cursor(code),
         {:ok, document, analysis} <- index(code, context),
         {:ok, results} <- Rename.rename(analysis, position, new_name, nil) do
      case results do
        [%Document.Changes{edits: edits, document: doc}] ->
          {:ok, edited_doc} =
            Document.apply_content_changes(doc, doc.version + 1, edits)

          {:ok, Document.to_string(edited_doc)}

        [] ->
          {:ok, Document.to_string(document)}
      end
    end
  end

  defp shift_document(%Document{} = document, padding) do
    start = Document.Position.new(document, 1, 1)
    edit = Document.Edit.new(padding, Document.Range.new(start, start))

    :ok =
      Document.Store.update(document.uri, fn doc ->
        Document.apply_content_changes(doc, doc.version + 1, [edit])
      end)
  end

  defp replace_document(%Document{} = document, new_text) do
    :ok =
      Document.Store.update(document.uri, fn doc ->
        {:ok,
         %{
           doc
           | lines: Document.new(doc.uri, new_text, doc.version + 1).lines,
             version: doc.version + 1
         }}
      end)
  end

  defp index(code, %{project: project, store: store}) do
    uri = module_uri(project)

    with :ok <- Document.Store.open(uri, code, 1),
         {:ok, document, analysis} <- Document.Store.fetch(uri, :analysis),
         {:ok, entries} <- Source.index(document.path, code) do
      Agent.update(store, fn _ -> entries end)
      {:ok, document, analysis}
    end
  end

  defp query_entries(store, subject, constraints, match_type) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)
    subject = to_string(subject)

    store
    |> Agent.get(& &1)
    |> Enum.filter(fn entry ->
      matches_constraint?(entry.type, type) and matches_constraint?(entry.subtype, subtype) and
        matches_subject?(to_string(entry.subject), subject, match_type)
    end)
  end

  defp matches_subject?(entry_subject, subject, :exact), do: entry_subject == subject

  defp matches_subject?(entry_subject, subject, :prefix),
    do: String.starts_with?(entry_subject, subject)

  defp matches_constraint?(_value, :_), do: true
  defp matches_constraint?(value, value), do: true

  defp matches_constraint?({kind, value}, {kind, pattern}),
    do: matches_constraint?(value, pattern)

  defp matches_constraint?(_, _), do: false

  defp module_uri(project) do
    project
    |> file_path(Path.join("lib", "my_module.ex"))
    |> Document.Path.ensure_uri()
  end
end
