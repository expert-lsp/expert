defmodule Expert.CodeMod.RenameTest.GenServerFixture do
  use GenServer

  def init(arg), do: {:ok, arg}
  def handle_call(_msg, _from, state), do: {:reply, :ok, state}
end

defmodule Expert.CodeMod.RenameTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.CodeSigil
  import Forge.Test.CursorSupport
  import Forge.Test.Fixtures

  alias Engine.CodeMod.Rename
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.ProcessCache
  alias Forge.Search.Indexer.Entry
  alias Forge.Search.Indexer.Source.Block

  setup do
    project = project()
    Engine.set_project(project)

    start_supervised!({Document.Store, derive: [analysis: &Forge.Ast.analyze/1]})
    start_supervised!(Engine.Dispatch)
    start_supervised!(Engine.ApplicationCache)

    runtime_versions = %{erlang: "engine-erlang", elixir: "engine-elixir"}

    Sqlite.destroy_all(project)
    on_exit(fn -> Sqlite.destroy_all(project) end)

    sqlite =
      start_supervised!(%{
        id: :sqlite,
        start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
      })

    {:ok, :empty} = Sqlite.prepare(sqlite)

    {:ok, store} = Agent.start_link(fn -> [] end)

    patch(Engine.ManagerApi, :search_store_exact, fn ^project, subject, constraints ->
      {type, subtype} = constraint_pair(constraints)
      {:ok, Sqlite.find_by_subject(project, subject, type, subtype)}
    end)

    patch(Engine.ManagerApi, :search_store_exact_many, fn ^project, subjects, constraints ->
      {type, subtype} = constraint_pair(constraints)
      {:ok, Sqlite.find_by_subjects(project, subjects, type, subtype)}
    end)

    patch(Engine.ManagerApi, :search_store_prefix, fn ^project, prefix, constraints ->
      {type, subtype} = constraint_pair(constraints)
      {:ok, Sqlite.find_by_prefix(project, prefix, type, subtype)}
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

    test "rename returns not_renamable for whitespace inside a function body", context do
      assert {:error, :not_renamable} =
               ~q[
        defmodule MyApp.Users do
          def run do
            |
            :ok
          end
        end
      ]
               |> rename("other", context)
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

  describe "rename/3 function" do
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

  describe "rename/3 defdelegate targets" do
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

  describe "rename/3 defdelegate heads" do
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

  describe "rename/3 specs" do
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

  describe "rename/3 imports" do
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

  describe "rename/3 __MODULE__ calls" do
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

  describe "rename/3 name validation" do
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

  describe "rename/3 stale references" do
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
               Rename.rename(analysis, position, "do_work")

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
               Rename.rename(analysis, position, "do_work")
    end
  end

  describe "rename/3 name conflicts" do
    test "returns name_conflict when the module already defines the new name with the same arity",
         context do
      assert {:error, {:name_conflict, {MyApp.Users, :existing, 1}, :already_defined}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(x), do: x
          def existing(x), do: x
        end
      ]
               |> rename("existing", context)
    end

    test "returns name_conflict when the existing definition is private", context do
      assert {:error, {:name_conflict, {MyApp.Users, :existing, 1}, :already_defined}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(x), do: x
          defp existing(x), do: x
        end
      ]
               |> rename("existing", context)
    end

    test "returns name_conflict when the existing definition is a macro", context do
      assert {:error, {:name_conflict, {MyApp.Users, :existing, 1}, :already_defined}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(x), do: x
          defmacro existing(x), do: x
        end
      ]
               |> rename("existing", context)
    end

    test "returns name_conflict when the existing definition is a delegate", context do
      assert {:error, {:name_conflict, {MyApp.Users, :existing, 1}, :already_defined}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(x), do: x
          defdelegate existing(x), to: Enum, as: :count
        end
      ]
               |> rename("existing", context)
    end

    test "renames when the new name only exists with a different arity", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(x), do: x
          def existing(x, y), do: {x, y}
        end
      ]
               |> rename("existing", context)

      assert result =~ "defp existing(x), do: x"
    end

    test "renames when another module defines the new name", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(x), do: x
        end

        defmodule MyApp.Other do
          def existing(x), do: x
        end
      ]
               |> rename("existing", context)

      assert result =~ "defp existing(x), do: x"
    end

    test "checks every arity that shares a definition with default arguments", context do
      assert {:error, {:name_conflict, {MyApp.Users, :existing, 1}, :already_defined}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1, 2)

          defp helper(a, b \\ 0), do: a + b
          def existing(x), do: x
        end
      ]
               |> rename("existing", context)
    end

    test "returns name_conflict when the new name is a Kernel function of the same arity",
         context do
      assert {:error, {:name_conflict, {MyApp.Users, :length, 1}, {:imported, Kernel}}} =
               ~q"""
                 defmodule MyApp.Users do
                   def run, do: |helper([])

                   defp helper(x), do: x
                 end
               """
               |> rename("length", context)
    end

    test "returns name_conflict when the new name is a Kernel guard", context do
      assert {:error, {:name_conflict, {MyApp.Users, :is_atom, 1}, {:imported, Kernel}}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(:a)

          defp helper(x), do: x
        end
      ]
               |> rename("is_atom", context)
    end

    test "returns name_conflict when the new name is a Kernel macro", context do
      assert {:error, {:name_conflict, {MyApp.Users, :unless, 2}, {:imported, Kernel}}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1, 2)

          defp helper(a, b), do: a + b
        end
      ]
               |> rename("unless", context)
    end

    test "returns name_conflict when a default arity matches a Kernel function", context do
      assert {:error, {:name_conflict, {MyApp.Users, :max, 2}, {:imported, Kernel}}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1)

          defp helper(a, b \\ 0), do: a + b
        end
      ]
               |> rename("max", context)
    end

    test "renames when the Kernel function has a different arity", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper(1, 2)

          defp helper(a, b), do: a + b
        end
      ]
               |> rename("length", context)

      assert result =~ "defp length(a, b)"
    end

    test "renames when Kernel imports are excluded for the new name", context do
      assert {:ok, result} =
               ~q"""
                 defmodule MyApp.Users do
                   import Kernel, except: [length: 1]

                   def run, do: |helper([])

                   defp helper(x), do: x
                 end
               """
               |> rename("length", context)

      assert result =~ "defp length(x)"
    end

    test "returns name_conflict when the new name is imported from a loaded module", context do
      assert {:error, {:name_conflict, {MyApp.Users, :map, 2}, {:imported, Enum}}} =
               ~q"""
                 defmodule MyApp.Users do
                   import Enum

                   def run, do: |helper([], 1)

                   defp helper(a, b), do: {a, b}
                 end
               """
               |> rename("map", context)
    end

    test "returns name_conflict when the new name is explicitly imported with only", context do
      assert {:error, {:name_conflict, {MyApp.Users, :map, 2}, {:imported, Enum}}} =
               ~q"""
                 defmodule MyApp.Users do
                   import Enum, only: [map: 2]

                   def run, do: |helper([], 1)

                   defp helper(a, b), do: {a, b}
                 end
               """
               |> rename("map", context)
    end

    test "renames when the new name is not in the only list of an import", context do
      assert {:ok, result} =
               ~q"""
                 defmodule MyApp.Users do
                   import Enum, only: [filter: 2]

                   def run, do: |helper([], 1)

                   defp helper(a, b), do: {a, b}
                 end
               """
               |> rename("map", context)

      assert result =~ "defp map(a, b)"
    end

    test "renames when the new name is in the except list of an import", context do
      assert {:ok, result} =
               ~q"""
                 defmodule MyApp.Users do
                   import Enum, except: [map: 2]

                   def run, do: |helper([], 1)

                   defp helper(a, b), do: {a, b}
                 end
               """
               |> rename("map", context)

      assert result =~ "defp map(a, b)"
    end

    test "renames when the module is imported only after the definition scope ends", context do
      assert {:ok, result} =
               ~q"""
                 defmodule MyApp.Users do
                   def run, do: |helper([], 1)

                   defp helper(a, b), do: {a, b}
                 end

                 defmodule MyApp.Other do
                   import Enum

                   def run, do: map([], & &1)
                 end
               """
               |> rename("map", context)

      assert result =~ "defp map(a, b)"
    end

    test "returns name_conflict when the new name is imported from an unloaded project module",
         context do
      assert {:error, {:name_conflict, {MyApp.Users, :fetch, 1}, {:imported, MyApp.Helpers}}} =
               ~q[
        defmodule MyApp.Helpers do
          def fetch(x), do: x
        end

        defmodule MyApp.Users do
          import MyApp.Helpers

          def run, do: __MODULE__.|helper(1)

          defp helper(x), do: x
        end
      ]
               |> rename("fetch", context)
    end

    test "returns name_conflict for macros imported from an unloaded project module", context do
      assert {:error, {:name_conflict, {MyApp.Users, :fetch, 1}, {:imported, MyApp.Helpers}}} =
               ~q[
        defmodule MyApp.Helpers do
          defmacro fetch(x), do: x
        end

        defmodule MyApp.Users do
          import MyApp.Helpers

          def run, do: __MODULE__.|helper(1)

          defp helper(x), do: x
        end
      ]
               |> rename("fetch", context)
    end

    test "renames when an unloaded project module does not define the new name", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Helpers do
          def other(x), do: x
        end

        defmodule MyApp.Users do
          import MyApp.Helpers

          def run, do: __MODULE__.|helper(1)

          defp helper(x), do: x
        end
      ]
               |> rename("fetch", context)

      assert result =~ "defp fetch(x), do: x"
    end

    test "renames when an unloaded project module import excludes the new name", context do
      assert {:ok, result} =
               ~q"""
                 defmodule MyApp.Helpers do
                   def fetch(x), do: x
                 end

                 defmodule MyApp.Users do
                   import MyApp.Helpers, except: [fetch: 1]

                   def run, do: __MODULE__.|helper(1)

                   defp helper(x), do: x
                 end
               """
               |> rename("fetch", context)

      assert result =~ "defp fetch(x), do: x"
    end

    test "returns the document unchanged when renaming to the current name", context do
      code = ~q[
        defmodule MyApp.Users do
          def run, do: helper()

          defp helper, do: :ok
        end
      ]

      assert {:ok, ^code} =
               code
               |> String.replace("def run, do: helper()", "def run, do: |helper()")
               |> rename("helper", context)
    end
  end

  describe "rename/3 unsupported functions" do
    test "refuses functions marked with @impl true", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, :impl}} =
               ~q[
        defmodule MyApp.Server do
          @impl true
          def |init(arg), do: {:ok, arg}
        end
      ]
               |> rename("start", context)
    end

    test "refuses functions marked with @impl and a behaviour module", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, :impl}} =
               ~q[
        defmodule MyApp.Server do
          @impl GenServer
          def |init(arg), do: {:ok, arg}
        end
      ]
               |> rename("start", context)
    end

    test "refuses functions when only a later clause has @impl", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :handle, 1}, :impl}} =
               ~q[
        defmodule MyApp.Server do
          def |handle(:a), do: 1

          @impl true
          def handle(:b), do: 2
        end
      ]
               |> rename("process", context)
    end

    test "refuses functions marked with @impl when called from elsewhere", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, :impl}} =
               ~q[
        defmodule MyApp.Server do
          @impl true
          def init(arg), do: {:ok, arg}

          def run, do: |init(1)
        end
      ]
               |> rename("start", context)
    end

    test "refuses functions marked with @impl that have default arguments", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 2}, :impl}} =
               ~q"""
                 defmodule MyApp.Server do
                   @impl true
                   def |init(arg, opts \\ []), do: {:ok, {arg, opts}}
                 end
               """
               |> rename("start", context)
    end

    test "renames functions after an @impl false", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Server do
          @impl false
          def |helper(arg), do: arg
        end
      ]
               |> rename("assist", context)

      assert result =~ "def assist(arg)"
    end

    test "renames functions that follow an @impl-annotated function", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Server do
          @impl true
          def init(arg), do: {:ok, arg}

          def |helper(arg), do: arg
        end
      ]
               |> rename("assist", context)

      assert result =~ "def assist(arg)"
      assert result =~ "def init(arg)"
    end

    test "refuses functions defined inside defimpl", context do
      assert {:error, {:unsupported_rename, _mfa, :defimpl}} =
               ~q"""
                 defmodule MyApp.User do
                   defstruct [:name]
                 end

                 defimpl MyApp.Render, for: MyApp.User do
                   def |render(user), do: user.name
                 end
               """
               |> rename("render", context)
    end

    test "refuses functions implementing a loaded behaviour without @impl", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, {:behaviour, GenServer}}} =
               ~q[
        defmodule MyApp.Server do
          @behaviour GenServer

          def |init(arg), do: {:ok, arg}
        end
      ]
               |> rename("start", context)
    end

    test "resolves aliased behaviours", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, {:behaviour, GenServer}}} =
               ~q[
        defmodule MyApp.Server do
          alias GenServer, as: GS
          @behaviour GS

          def |init(arg), do: {:ok, arg}
        end
      ]
               |> rename("start", context)
    end

    test "refuses functions implementing callbacks of a behaviour injected by use", context do
      assert {:error,
              {:unsupported_rename, {Expert.CodeMod.RenameTest.GenServerFixture, :handle_call, 3},
               {:behaviour, GenServer}}} =
               ~q[
        defmodule Expert.CodeMod.RenameTest.GenServerFixture do
          use GenServer

          def |handle_call(_msg, _from, state), do: {:reply, :ok, state}
        end
      ]
               |> rename("answer", context)
    end

    test "renames functions that are not callbacks of the declared behaviour", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Server do
          @behaviour GenServer

          def |helper(arg), do: arg
        end
      ]
               |> rename("assist", context)

      assert result =~ "def assist(arg)"
    end

    test "renames functions with a callback name but a different arity", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Server do
          @behaviour GenServer

          def |init(a, b), do: {a, b}
        end
      ]
               |> rename("assist", context)

      assert result =~ "def assist(a, b)"
    end

    test "renames functions when the declared behaviour is not loaded", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Server do
          @behaviour MyApp.NotLoaded

          def |init(arg), do: {:ok, arg}
        end
      ]
               |> rename("start", context)

      assert result =~ "def start(arg)"
    end

    test "refuses functions listed in defoverridable", context do
      assert {:error, {:unsupported_rename, {MyApp.Base, :child, 1}, :overridable}} =
               ~q[
        defmodule MyApp.Base do
          def |child(arg), do: arg

          defoverridable child: 1
        end
      ]
               |> rename("kid", context)
    end

    test "refuses only the arities listed in defoverridable", context do
      assert {:ok, result} =
               ~q[
        defmodule MyApp.Base do
          def |child(a, b), do: {a, b}
          def child(arg), do: arg

          defoverridable child: 1
        end
      ]
               |> rename("kid", context)

      assert result =~ "def kid(a, b)"
      assert result =~ "def child(arg)"
    end

    test "refuses functions defined inside a quote block", context do
      assert {:error, {:unsupported_rename, {MyApp.Base, :child, 1}, :quoted}} =
               ~q[
        defmodule MyApp.Base do
          defmacro __using__(_opts) do
            quote do
              def |child(arg), do: arg
            end
          end
        end
      ]
               |> rename("kid", context)
    end

    test "refuses functions injected by use", context do
      code = ~q[
        defmodule MyApp.Users do
          use MyApp.Base

          def run, do: __MODULE__.|injected()
        end
      ]

      {position, code} = pop_cursor(code)
      {:ok, document, analysis} = index(code, context)

      injected =
        document.path
        |> Entry.definition(
          Block.root(),
          "MyApp.Users.injected/0",
          {:function, :public},
          Document.Range.new(
            Document.Position.new(document, 2, 3),
            Document.Position.new(document, 2, 18)
          ),
          :my_app
        )
        |> Entry.put_metadata(%{
          via: :use,
          original_mfa: "MyApp.Base.injected/0"
        })

      add_entries(context, [injected])

      assert {:error, {:unsupported_rename, {MyApp.Users, :injected, 0}, :use_injected}} =
               Rename.rename(analysis, position, "other")
    end

    test "returns the unsupported error from prepare", context do
      assert {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, :impl}} =
               ~q[
        defmodule MyApp.Server do
          @impl true
          def |init(arg), do: {:ok, arg}
        end
      ]
               |> prepare(context)
    end

    test "prepares functions that are not constrained by a behaviour", context do
      assert {:ok, "helper", _} =
               ~q[
        defmodule MyApp.Server do
          @behaviour GenServer

          def |helper(arg), do: arg
        end
      ]
               |> prepare(context)
    end
  end

  describe "rename/3 index readiness" do
    setup %{project: project} do
      patch(Engine.ManagerApi, :search_store_prefix, fn ^project, _, _ -> {:error, :loading} end)
      :ok
    end

    test "prepare returns index_not_ready while the index is loading", context do
      assert {:error, :index_not_ready} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> prepare(context)
    end

    test "rename returns index_not_ready while the index is loading", context do
      assert {:error, :index_not_ready} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> rename("do_work", context)
    end

    test "rename returns index_not_ready when the index starts loading after the prefix search",
         %{project: project} = context do
      patch(Engine.ManagerApi, :search_store_prefix, fn ^project, prefix, constraints ->
        {type, subtype} = constraint_pair(constraints)
        {:ok, Sqlite.find_by_prefix(project, prefix, type, subtype)}
      end)

      patch(Engine.ManagerApi, :search_store_exact_many, fn ^project, _, _ ->
        {:error, :loading}
      end)

      assert {:error, :index_not_ready} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> rename("do_work", context)
    end

    test "prepare does not search for references", %{project: project} = context do
      patch(Engine.ManagerApi, :search_store_prefix, fn ^project, prefix, constraints ->
        {type, subtype} = constraint_pair(constraints)
        {:ok, Sqlite.find_by_prefix(project, prefix, type, subtype)}
      end)

      patch(Engine.ManagerApi, :search_store_exact_many, fn ^project, _, _ ->
        flunk("prepare must not search for references")
      end)

      assert {:ok, "helper", _range} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> prepare(context)
    end

    test "prepare ignores the index for entities that are not functions", context do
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
  end

  describe "rename/3 search failures" do
    test "prepare returns the failure when the prefix search fails",
         %{project: project} = context do
      patch_prefix_search(project, {:error, :prefix_boom})

      assert {:error, {:search_failed, :prefix_boom}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> prepare(context)
    end

    test "rename returns the failure when the prefix search fails",
         %{project: project} = context do
      patch_prefix_search(project, {:error, :prefix_boom})

      assert {:error, {:search_failed, :prefix_boom}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> rename("do_work", context)
    end

    test "rename returns the failure when the exact search fails",
         %{project: project} = context do
      patch(Engine.ManagerApi, :search_store_exact_many, fn ^project, _, _ ->
        {:error, :exact_boom}
      end)

      assert {:error, {:search_failed, :exact_boom}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> rename("do_work", context)
    end

    test "prepare returns the failure when the store is unavailable",
         %{project: project} = context do
      patch_prefix_search(project, [])

      assert {:error, {:search_failed, :unavailable}} =
               ~q[
        defmodule MyApp.Users do
          def run, do: |helper()

          defp helper, do: :ok
        end
      ]
               |> prepare(context)
    end
  end

  describe "rename/3 document versions" do
    setup %{project: project} do
      path = file_path(project, Path.join("lib", "unopened_rename_target.ex"))
      File.write!(path, "defmodule MyApp.Other do\n  def helper, do: :ok\nend\n")
      on_exit(fn -> File.rm(path) end)

      {:ok, unopened_path: path}
    end

    test "carries the editor version for open documents and nil for unopened files", context do
      code = ~q[
        defmodule MyApp.Users do
          def run, do: MyApp.Other.|helper()
        end
      ]

      {position, code} = pop_cursor(code)
      {:ok, document, analysis} = index(code, context)

      {:ok, other_entries} =
        Source.index(context.unopened_path, File.read!(context.unopened_path))

      add_entries(context, other_entries)

      assert {:ok, results} = Rename.rename(analysis, position, "do_work")

      by_path = Map.new(results, &{&1.document.path, &1})

      assert %Document.Changes{version: 1} = by_path[document.path]

      unopened_path =
        context.unopened_path |> Document.Path.ensure_uri() |> Document.Path.ensure_path()

      assert %Document.Changes{version: nil} = by_path[unopened_path]
    end
  end

  # Helpers

  describe "prepare/2 module" do
    test "returns module name", context do
      {:ok, result, _} =
        ~q[
        defmodule |Users do
        end
      ]
        |> prepare(context)

      assert result == "Users"
    end

    test "returns full module name", context do
      {:ok, result, _} =
        ~q[
        defmodule MyApp.|Users do
        end
      ]
        |> prepare(context)

      assert result == "MyApp.Users"
    end

    test "returns full module name when cursor is in the middle", context do
      {:ok, result, _} =
        ~q[
        defmodule My|App.Users do
        end
      ]
        |> prepare(context)

      assert result == "MyApp.Users"
    end

    test "returns Inner instead of MyApp.Test.Inner for a nested module", context do
      {:ok, result, _} =
        ~q[
        defmodule MyApp.Test do
          defmodule |Inner do
          end
        end
      ]
        |> prepare(context)

      assert result == "Inner"
    end

    test "returns a multi-segment relative module name", context do
      {:ok, result, _} =
        ~q[
        defmodule MyApp.Users do
          defmodule Admin.|Query do
          end
        end
      ]
        |> prepare(context)

      assert result == "Admin.Query"
    end

    test "prepares an Ecto repo declaration from source while the index is loading", context do
      patch(Engine.ManagerApi, :search_store_exact, {:error, :loading})

      assert {:ok, "MyApp.Repo", _range} =
               ~q[
               defmodule MyApp.|Repo do
                 use Ecto.Repo,
                   otp_app: :my_app,
                   adapter: Ecto.Adapters.Postgres
               end
               ]
               |> prepare(context)
    end

    test "prepares a protocol declaration from source while the index is loading", context do
      patch(Engine.ManagerApi, :search_store_exact, {:error, :loading})

      assert {:ok, "MyApp.Protocol", _range} =
               ~q[
               defprotocol MyApp.|Protocol do
                 def run(value)
               end
               ]
               |> prepare(context)
    end

    test "returns nil for module reference", context do
      assert {:ok, nil} =
               ~q[
        defmodule MyApp.Users do
        end

        defmodule MyApp.Accounts do
          alias |MyApp.Users
        end
      ]
               |> prepare(context)
    end
  end

  describe "rename/4 module name validation" do
    for invalid_name <- [
          "",
          "Elixir",
          "my_app.Users",
          "MyApp..Users",
          "MyApp.Users;System.halt()"
        ] do
      test "rejects invalid module name #{inspect(invalid_name)}", context do
        assert {:error, {:invalid_module_name, unquote(invalid_name)}} =
                 ~q[defmodule |MyApp.Users do
                 end]
                 |> rename(unquote(invalid_name), context)
      end
    end
  end

  describe "rename/4 module destination" do
    test "rejects an existing destination module", context do
      assert {:error, {:module_already_exists, "MyApp.Accounts"}} =
               ~q[
               defmodule |MyApp.Users do
               end
               defmodule MyApp.Accounts do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end

    test "rejects an existing destination descendant", context do
      assert {:error, {:module_already_exists, "MyApp.Accounts.Query"}} =
               ~q[
               defmodule |MyApp.Users do
               end
               defmodule MyApp.Users.Query do
               end
               defmodule MyApp.Accounts.Query do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end

    test "rejects an existing destination protocol", context do
      assert {:error, {:module_already_exists, "MyApp.Accounts"}} =
               ~q[
               defmodule |MyApp.Users do
               end
               defprotocol MyApp.Accounts do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end

    test "allows the name of a module whose file is gone", %{project: project} = context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, _document, analysis} = index(code, context)
      path = file_path(project, "lib/rename_missing_accounts.ex")
      {:ok, entries} = Source.index(path, "defmodule MyApp.Accounts do\nend\n")
      add_entries(context, entries)

      assert {:ok, [%Document.Changes{}]} = Rename.rename(analysis, position, "MyApp.Accounts")
    end

    test "allows an existing destination namespace", context do
      assert {:ok, result} =
               ~q[
               defmodule |Parent2 do
               end
               defmodule Parent.ChildA do
               end
               defmodule Parent.ChildB do
               end
               ]
               |> rename("Parent", context)

      assert result =~ "defmodule Parent do"
      assert result =~ "defmodule Parent.ChildA do"
      assert result =~ "defmodule Parent.ChildB do"
    end
  end

  describe "rename/4 module index readiness" do
    test "returns an error when exact references are unavailable", context do
      patch(Engine.ManagerApi, :search_store_exact, {:error, :loading})

      assert {:error, :index_not_ready} =
               ~q[
               defmodule |MyApp.Users do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end

    test "returns an error when descendant references are unavailable", context do
      patch(Engine.ManagerApi, :search_store_prefix, {:error, :loading})

      assert {:error, :index_not_ready} =
               ~q[
               defmodule |MyApp.Users do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end

    test "returns an error when exact reference search is unavailable", context do
      patch(Engine.ManagerApi, :search_store_exact, [])

      assert {:error, {:search_failed, :unavailable}} =
               ~q[
               defmodule |MyApp.Users do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end

    test "returns an error when descendant reference search is unavailable", context do
      patch(Engine.ManagerApi, :search_store_prefix, [])

      assert {:error, {:search_failed, :unavailable}} =
               ~q[
               defmodule |MyApp.Users do
               end
               ]
               |> rename("MyApp.Accounts", context)
    end
  end

  describe "rename/4 module" do
    test "renames an Ecto repo declaration", context do
      assert {:ok, result} =
               ~q[
               defmodule MyApp.|Repo do
                 use Ecto.Repo,
                   otp_app: :my_app,
                   adapter: Ecto.Adapters.Postgres
               end
               ]
               |> rename("MyApp.DataRepo", context)

      assert result =~ ~S[defmodule MyApp.DataRepo do]
    end

    test "renames a protocol declaration", context do
      assert {:ok, result} =
               ~q[
               defprotocol MyApp.|Protocol do
                 def run(value)
               end
               ]
               |> rename("MyApp.Runnable", context)

      assert result =~ ~S[defprotocol MyApp.Runnable do]
    end

    test "renames at definition", context do
      {:ok, result} =
        ~q[
        defmodule |Users do
        end
      ]
        |> rename("Accounts", context)

      assert result =~ ~S[defmodule Accounts do]
    end

    test "fails at alias reference", context do
      assert {:error, :not_renamable} ==
               ~q[
        defmodule MyApp.Accounts do
          alias |MyApp.Users
        end
      ]
               |> rename("Members", context)
    end

    test "fails at module call reference", context do
      assert {:error, :not_renamable} ==
               ~q[
        defmodule MyApp.Accounts do
          alias MyApp.Users
          Use|rs.list()
        end
      ]
               |> rename("Members", context)
    end

    test "renames multi-part module", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Auth.|Session do
        end
      ]
        |> rename("MyApp.Auth.Token", context)

      assert result =~ ~S[defmodule MyApp.Auth.Token do]
    end

    test "renames middle segment", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Auth.|Session do
        end
      ]
        |> rename("MyApp.Identity.Session", context)

      assert result =~ ~S[defmodule MyApp.Identity.Session do]
    end

    test "simplifies module name", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Auth.|Session do
        end
      ]
        |> rename("MyApp.Session", context)

      assert result =~ ~S[defmodule MyApp.Session do]
    end

    test "does not qualify a renamed nested module declaration", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Test do
          defmodule |Inner do
          end
        end

        defmodule MyApp.TestTest do
          alias MyApp.Test.Inner
        end
      ]
        |> rename("InnerRenamed", context)

      assert result == ~q[
        defmodule MyApp.Test do
          defmodule InnerRenamed do
          end
        end

        defmodule MyApp.TestTest do
          alias MyApp.Test.InnerRenamed
        end
      ]

      refute result =~ "defmodule MyApp.Test.InnerRenamed"
    end

    test "does not rename the same nested name under another module", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Test do
          defmodule |Inner do
          end
        end

        defmodule OtherApp.Test do
          defmodule Inner do
          end
        end

        defmodule MyApp.Consumer do
          alias MyApp.Test.Inner
        end

        defmodule OtherApp.Consumer do
          alias OtherApp.Test.Inner
        end
      ]
        |> rename("InnerRenamed", context)

      assert result =~ ~S[alias MyApp.Test.InnerRenamed]
      assert result =~ ~S[defmodule OtherApp.Test do]
      assert result =~ ~S[alias OtherApp.Test.Inner]
      refute result =~ ~S[alias OtherApp.Test.InnerRenamed]
    end

    test "renames a declaration of the module in another file",
         %{project: project} = context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, _document, analysis} = index(code, context)
      path = file_path(project, "lib/rename_second_declaration.ex")
      declaration = "defmodule MyApp.Users do\nend\n"
      File.write!(path, declaration)
      on_exit(fn -> File.rm!(path) end)

      {:ok, entries} = Source.index(path, declaration)
      add_entries(context, entries)

      assert {:ok, changes} = Rename.rename(analysis, position, "MyApp.Accounts")
      declaration_uri = Document.Path.ensure_uri(path)

      assert %Document.Changes{document: document, edits: edits} =
               Enum.find(changes, &(&1.document.uri == declaration_uri))

      {:ok, renamed} = Document.apply_content_changes(document, document.version + 1, edits)
      assert Document.to_string(renamed) =~ "defmodule MyApp.Accounts do"
    end

    test "renames a nested declaration relative to its enclosing module", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp do
          defmodule Users do
          end
        end
        ]
        |> rename("MyApp.Core.Accounts", context)

      assert result =~ "  defmodule Core.Accounts do"
    end

    test "rejects a nested declaration that would leave its enclosing module", context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp do
          defmodule Users do
          end
        end
        ])

      {:ok, document, analysis} = index(code, context)

      assert {:error, {:nested_declaration, path, %Document.Range{} = range}} =
               Rename.rename(analysis, position, "Other.Accounts")

      assert path == document.path
      assert range.start.line == 5
    end

    test "leaves a declaration written through an alias with as: unchanged", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
        end

        alias MyApp.Users, as: U

        defmodule U.Query do
        end
        ]
        |> rename("Other.Accounts", context)

      assert result =~ "alias Other.Accounts, as: U"
      assert result =~ "defmodule U.Query do"
    end

    test "keeps every requested segment in a call through the nested module's alias", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          defmodule |Query do
            def all, do: :ok
          end

          def all, do: Query.all()
        end
      ]
        |> rename("Admin.Filter", context)

      assert result =~ ~S[defmodule Admin.Filter do]
      assert result =~ ~S[def all, do: Admin.Filter.all()]
    end

    test "renames a nested module declared with several segments", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          defmodule Admin.|Filter do
            def all, do: :ok
          end

          def all, do: Admin.Filter.all()
        end

        defmodule MyApp.UsersTest do
          alias MyApp.Users.Admin.Filter

          def all, do: {Filter.all(), MyApp.Users.Admin.Filter.all()}
        end
      ]
        |> rename("Query", context)

      assert result =~ ~S[defmodule Query do]
      assert result =~ ~S[def all, do: Query.all()]
      assert result =~ ~S[alias MyApp.Users.Query]
      assert result =~ ~S[def all, do: {Query.all(), MyApp.Users.Query.all()}]
    end

    test "qualifies a call on a nested module that leaves its aliased parent", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          defmodule Admin.|Filter do
            def all, do: :ok
          end

          def all, do: Admin.Filter.all()
        end

        defmodule MyApp.UsersTest do
          alias MyApp.Users.Admin

          def all, do: Admin.Filter.all()
        end
      ]
        |> rename("Staff.Filter", context)

      assert result =~ ~S[defmodule Staff.Filter do]
      assert result =~ ~S[def all, do: Staff.Filter.all()]
      assert result =~ ~S[def all, do: MyApp.Users.Staff.Filter.all()]
    end

    test "preserves every segment requested for a relative declaration", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Users do
          defmodule |Query do
          end
        end

        defmodule MyApp.UsersTest do
          alias MyApp.Users.Query
        end
      ]
        |> rename("Admin.Filter", context)

      assert result =~ ~S[defmodule Admin.Filter do]
      assert result =~ ~S[alias MyApp.Users.Admin.Filter]
    end

    test "renames multi-alias syntax", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Accounts do
        end

        defmodule MyApp.Web do
          alias MyApp.{
            Users, Accounts,
            Auth.Session
          }
        end
      ]
        |> rename("MyApp.Members", context)

      assert result =~ ~S[  Users, Members,]
    end

    test "renames the shared prefix in multi-alias syntax", context do
      {:ok, result} =
        ~q[
        defmodule Parent.|Child do
        end

        defmodule Parent do
          alias Parent.{Child}
        end
        ]
        |> rename("Parent2.Child", context)

      assert result =~ ~S[alias Parent2.{Child}]
    end

    test "preserves grouped-alias siblings when a member changes namespace", context do
      {:ok, result} =
        ~q[
        defmodule Parent.|Child do
        end

        defmodule Consumer do
          alias Parent.{
            # keep this comment
            Child, Other
          }, warn: false
        end
        ]
        |> rename("Parent2.Child", context)

      assert result =~ "# keep this comment"
      assert result =~ "alias Parent2.Child, warn: false\n  alias Parent.Other, warn: false"
      assert match?({:ok, _, _}, Forge.Ast.from(result))
    end

    test "renames a grouped-alias member under an aliased base", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Auth.|Session do
        end

        defmodule MyApp.Auth.Other do
        end

        defmodule Consumer do
          alias MyApp.Auth
          alias Auth.{Session, Other}
        end
        ]
        |> rename("MyApp.Identity.Token", context)

      assert result =~ "alias MyApp.Identity.Token\n  alias Auth.Other"
      assert match?({:ok, _, _}, Forge.Ast.from(result))
    end

    test "keeps a grouped alias whose aliased base is renamed", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Auth do
        end

        defmodule MyApp.Auth.Session do
        end

        defmodule MyApp.Auth.Other do
        end

        defmodule Consumer do
          alias MyApp.Auth
          alias Auth.{Session, Other}
        end
        ]
        |> rename("MyApp.Core.Identity", context)

      assert result =~ "alias MyApp.Core.Identity\n  alias Identity.{Session, Other}"
    end

    test "renames multiple affected grouped-alias members", context do
      {:ok, result} =
        ~q[
        defmodule Parent.|Child do
        end

        defmodule Parent.Child.Sub do
        end

        defmodule Consumer do
          alias Parent.{Other, Child, Child.Sub,}
        end
        ]
        |> rename("Parent2.RenamedChild", context)

      assert result =~
               "alias Parent.Other\n  alias Parent2.RenamedChild\n  alias Parent2.RenamedChild.Sub"

      assert match?({:ok, _, _}, Forge.Ast.from(result))
    end

    test "keeps split grouped aliases inside their enclosing expression", context do
      {:ok, result} =
        ~q[
        defmodule Parent.|Child do
        end

        defmodule Consumer do
          if enabled?(), do: alias Parent.{Child, Other}
        end
        ]
        |> rename("Parent2.Child", context)

      assert result =~ "if enabled?(), do: (alias Parent2.Child; alias Parent.Other)"
      assert match?({:ok, _, _}, Forge.Ast.from(result))
    end
  end

  describe "rename/4 module references" do
    test "renames the module a defdelegate points to", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
          def all, do: :ok
        end

        defmodule MyApp.Facade do
          defdelegate all(), to: MyApp.Users
        end
      ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[defdelegate all(), to: MyApp.Accounts]
    end

    test "renames use reference", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.Web do
          use MyApp.Users
        end
        ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[use MyApp.Accounts]
    end

    test "renames local use reference", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Auth.Session do
        end

        defmodule MyApp.Web do
          alias MyApp.Auth.Session
          use Session
        end
        ]
        |> rename("MyApp.Identity.Token", context)

      assert result =~ ~S[alias MyApp.Identity.Token]
      assert result =~ ~S[use Token]
    end

    test "renames use reference through alias", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Auth.Session do
        end

        defmodule MyApp.Web do
          alias MyApp.Auth, as: Auth
          alias MyApp.Identity.Token
          use Auth.Session
        end
        ]
        |> rename("MyApp.Identity.Token", context)

      assert result =~ ~S[use MyApp.Identity.Token]
      refute result =~ ~S[use Identity.Token]
    end

    test "keeps explicit alias in use reference", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Auth.Session do
        end

        defmodule MyApp.Web do
          alias MyApp.Auth.Session, as: Session
          use Session
        end
        ]
        |> rename("MyApp.Identity.Token", context)

      assert result =~ ~S[alias MyApp.Identity.Token, as: Session]
      assert result =~ ~S[use Session]
    end

    test "keeps explicit alias for single segment module", context do
      {:ok, result} =
        ~q[
        defmodule |Users do
        end

        defmodule MyApp.Web do
          alias Users, as: Users
          use Users
        end
        ]
        |> rename("Accounts", context)

      assert result =~ ~S[alias Accounts, as: Users]
      assert result =~ ~S[use Users]
    end

    test "does not rename similar module names", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.UsersTest do
        end
        ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[defmodule MyApp.UsersTest do]
    end

    test "renames local references when local name changes", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.UsersTest do
          alias MyApp.Users
          Users.list()
        end
        ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[alias MyApp.Accounts]
      assert result =~ ~S[ Accounts.list()]
    end

    test "keeps local reference when local name unchanged", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.Admin do
          alias MyApp.Users

          Users.list() # no change
        end
      ]
        |> rename("MyApp.Core.Users", context)

      assert result =~ ~S[defmodule MyApp.Core.Users do]
      assert result =~ ~S[alias MyApp.Core.Users]
      assert result =~ ~S[ Users.list() # no change]
    end

    test "keeps local reference when only prefix changes", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Core.Utils do
        end

        defmodule MyApp.Web do
          alias MyApp.Core.Utils

          Utils.format() # no change
        end
      ]
        |> rename("MyApp.Shared.Utils", context)

      assert result =~ ~S[defmodule MyApp.Shared.Utils do]
      assert result =~ ~S[alias MyApp.Shared.Utils]
      assert result =~ ~S[ Utils.format() # no change]
    end
  end

  describe "rename/4 module descendants" do
    test "renames descendants", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
        end

        defmodule MyApp.Users.Query do
        end
      ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[defmodule MyApp.Accounts.Query]
      assert result =~ ~S[defmodule MyApp.Accounts do]
    end

    test "renames descendants when expanding name", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
          alias MyApp.Users.Query
        end

        defmodule MyApp.Users.Query do
        end
      ]
        |> rename("MyApp.Core.Users", context)

      assert result =~ ~S[defmodule MyApp.Core.Users]
      assert result =~ ~S[alias MyApp.Core.Users.Query]
      assert result =~ ~S[defmodule MyApp.Core.Users.Query do]
    end

    test "renames a call on a descendant when expanding name", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
        end

        defmodule MyApp.Users.Query do
          def all, do: :ok
        end

        defmodule MyApp.Consumer do
          def run, do: MyApp.Users.Query.all()
        end
      ]
        |> rename("MyApp.Core.Accounts", context)

      assert result =~ ~S[def run, do: MyApp.Core.Accounts.Query.all()]
    end

    test "renames a call on a descendant reached through an alias", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
        end

        defmodule MyApp.Users.Query do
          def all, do: :ok
        end

        defmodule MyApp.Consumer do
          alias MyApp.Users

          def run, do: Users.Query.all()
          def run_again, do: MyApp.Users.Query.all()
        end
      ]
        |> rename("Other.Accounts", context)

      assert result =~ ~S[alias Other.Accounts]
      assert result =~ ~S[def run, do: Accounts.Query.all()]
      assert result =~ ~S[def run_again, do: Other.Accounts.Query.all()]
    end

    test "qualifies a call on a descendant that leaves its aliased ancestor", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.Core.|Users do
        end

        defmodule MyApp.Core.Users.Query do
          def all, do: :ok
        end

        defmodule MyApp.Consumer do
          alias MyApp.Core

          def run, do: Core.Users.Query.all()
        end
      ]
        |> rename("MyApp.Users", context)

      assert result =~ ~S[def run, do: MyApp.Users.Query.all()]
    end

    test "renames descendants with multi-part expansion", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Auth do
        end

        defmodule MyApp.Auth.Session do
        end

        defmodule MyApp.AuthTest do
          alias MyApp.Auth
          alias MyApp.Auth.Session
        end
      ]
        |> rename("MyApp.Auth.OAuth", context)

      assert result =~ ~S[defmodule MyApp.Auth.OAuth do]
      assert result =~ ~S[alias MyApp.Auth.OAuth]
      assert result =~ ~S[alias MyApp.Auth.OAuth.Session]
    end

    test "handles repeated module name in path", context do
      {:ok, result} =
        ~q[
          defmodule MyApp.Core.MyApp.|Core do
          end

          defmodule MyApp.Core.MyApp.Core.Utils do
          end

          defmodule MyApp.Web do
            alias MyApp.Core.MyApp.Core.Utils
          end
        ]
        |> rename("MyApp.Core.MyApp.Shared", context)

      assert result =~ ~S[defmodule MyApp.Core.MyApp.Shared do]
      assert result =~ ~S[defmodule MyApp.Core.MyApp.Shared.Utils do]
      assert result =~ ~S[alias MyApp.Core.MyApp.Shared.Utils]
    end

    test "skips same-named nested modules", context do
      {:ok, result} =
        ~q[
        defmodule MyApp.|Users do
          defmodule Users do # skip this
          end
        end

        defmodule MyApp.Admin do
          alias MyApp.Users.Users
        end
      ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[defmodule MyApp.Accounts do]
      assert result =~ ~S[defmodule Users do # skip this]
      assert result =~ ~S[alias MyApp.Accounts.Users]
    end

    test "renames when removing middle segment", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Core.Users do
        end

        defmodule MyApp.Core.Users.Query do
          alias MyApp.Core.Users.Query
        end
      ]
        |> rename("MyApp.Users", context)

      assert result =~ ~S[defmodule MyApp.Users.Query do]
      assert result =~ ~S[alias MyApp.Users.Query]
    end

    test "does not rename modules containing old suffix as substring", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Ast do
        end

        defmodule MyApp.Parser do
          alias MyApp.Ast.Detection

          Detection.Bitstring.detected?() # Bitstring contains the old suffix: `st`
        end
      ]
        |> rename("MyApp.AST", context)

      refute result =~ ~S[Detection.BitSTring.detected?()]
    end
  end

  describe "rename/4 module structs" do
    test "renames struct references", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.User do
          defstruct name: nil, email: nil
        end

        defmodule MyApp.Accounts do
          def new do
            %MyApp.User{}
          end
        end
      ]
        |> rename("MyApp.Account", context)

      assert result =~ ~S[defmodule MyApp.Account do]
      assert result =~ ~S[%MyApp.Account{}]
    end

    test "renames struct in pattern matching", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.User do
          defstruct name: nil, email: nil
        end

        defmodule MyApp.Accounts do
          def get_name(%MyApp.User{name: name}), do: name
        end
      ]
        |> rename("MyApp.Account", context)

      assert result =~ ~S[def get_name(%MyApp.Account{name: name})]
    end

    test "renames struct update syntax", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.User do
          defstruct name: nil, email: nil
        end

        defmodule MyApp.Accounts do
          def update(user, name) do
            %MyApp.User{user | name: name}
          end
        end
      ]
        |> rename("MyApp.Account", context)

      assert result =~ ~S[%MyApp.Account{user | name: name}]
    end
  end

  describe "rename/4 module edge cases" do
    test "does not rename module with similar prefix", context do
      # MyApp.User should not affect MyApp.UserProfile
      {:ok, result} =
        ~q[
        defmodule |MyApp.User do
        end

        defmodule MyApp.UserProfile do
        end

        defmodule MyApp.Consumer do
          alias MyApp.User
          alias MyApp.UserProfile
        end
      ]
        |> rename("MyApp.Account", context)

      assert result =~ ~S[defmodule MyApp.Account do]
      # UserProfile should NOT be renamed
      assert result =~ ~S[defmodule MyApp.UserProfile do]
      assert result =~ ~S[alias MyApp.UserProfile]
    end

    test "does not rename module that contains old name as substring", context do
      # Renaming MyApp.API should not affect MyApp.SomeAPIService
      {:ok, result} =
        ~q[
        defmodule |MyApp.API do
        end

        defmodule MyApp.SomeAPIService do
        end
      ]
        |> rename("MyApp.Gateway", context)

      assert result =~ ~S[defmodule MyApp.Gateway do]
      # SomeAPIService should NOT be renamed to SomeGatewayService
      assert result =~ ~S[defmodule MyApp.SomeAPIService do]
    end

    test "correctly renames when old and new names share common prefix", context do
      # MyApp.User -> MyApp.UserAccount (extending the name)
      {:ok, result} =
        ~q[
        defmodule |MyApp.User do
        end

        defmodule MyApp.Consumer do
          alias MyApp.User
        end
      ]
        |> rename("MyApp.UserAccount", context)

      assert result =~ ~S[defmodule MyApp.UserAccount do]
      assert result =~ ~S[alias MyApp.UserAccount]
    end

    test "correctly renames when new name is shorter", context do
      # MyApp.UserAccount -> MyApp.User (shortening the name)
      {:ok, result} =
        ~q[
        defmodule |MyApp.UserAccount do
        end

        defmodule MyApp.Consumer do
          alias MyApp.UserAccount
        end
      ]
        |> rename("MyApp.User", context)

      assert result =~ ~S[defmodule MyApp.User do]
      assert result =~ ~S[alias MyApp.User]
    end

    test "handles renaming module with single segment name", context do
      {:ok, result} =
        ~q[
        defmodule |Users do
        end

        defmodule Consumer do
          alias Users
        end
      ]
        |> rename("Accounts", context)

      assert result =~ ~S[defmodule Accounts do]
      assert result =~ ~S[alias Accounts]
    end

    test "renames single segment module to full module name", context do
      {:ok, result} =
        ~q[
        defmodule |Users do
        end

        defmodule MyApp.Web do
          use Users
        end
      ]
        |> rename("MyApp.Accounts", context)

      assert result =~ ~S[defmodule MyApp.Accounts do]
      assert result =~ ~S[use MyApp.Accounts]
    end

    test "handles renaming to completely different module path", context do
      # MyApp.Users -> OtherApp.Accounts (different prefix entirely)
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.Consumer do
          alias MyApp.Users
        end
      ]
        |> rename("OtherApp.Accounts", context)

      assert result =~ ~S[defmodule OtherApp.Accounts do]
      assert result =~ ~S[alias OtherApp.Accounts]
    end

    test "renames deeply nested module correctly", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Core.Domain.Users.Query do
        end

        defmodule MyApp.Web do
          alias MyApp.Core.Domain.Users.Query
        end
      ]
        |> rename("MyApp.Core.Domain.Users.Filter", context)

      assert result =~ ~S[defmodule MyApp.Core.Domain.Users.Filter do]
      assert result =~ ~S[alias MyApp.Core.Domain.Users.Filter]
    end

    test "does not corrupt nearby code when renaming", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
          @moduledoc "Users module"

          def list, do: :ok
        end

        defmodule MyApp.UsersTest do
          use ExUnit.Case
        end
      ]
        |> rename("MyApp.Accounts", context)

      # Verify the module is renamed
      assert result =~ ~S[defmodule MyApp.Accounts do]
      # Verify other code is preserved
      assert result =~ ~S[@moduledoc "Users module"]
      assert result =~ ~S[def list, do: :ok]
      # UsersTest should NOT be renamed (different module)
      assert result =~ ~S[defmodule MyApp.UsersTest do]
    end
  end

  describe "rename/4 module file rename eligibility" do
    test "checks file rename eligibility once per document", context do
      patch(Rename.File, :maybe_rename, nil)

      assert {:ok, _result} =
               ~q[
               defmodule |MyApp.Users do
                 def current, do: MyApp.Users
               end
               ]
               |> rename("MyApp.Accounts", context)

      assert_called_once(
        Rename.File.maybe_rename(_, %Engine.CodeMod.Rename.Entry{subtype: :definition}, _)
      )
    end

    test "does not rename a nested module's file", context do
      {:ok, {_applied, nil}} =
        ~q[
        defmodule MyApp.Server do
          defmodule |State do
          end
        end
        ]
        |> rename_with_file("Config", "lib/my_app/server.ex", context)
    end

    test "does not rename a file with multiple top-level modules", context do
      assert {:ok, {_applied, nil}} =
               ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.Accounts do
        end
        ]
               |> rename_with_file("Members", "lib/my_app/users.ex", context)
    end

    test "does not rename a file when its path matches neither convention", context do
      assert {:ok, {_applied, nil}} =
               ~q[
        defmodule |MyApp.Orders do
        end
        ]
               |> rename_with_file("MyApp.Ordering", "lib/my_app/index.ex", context)
    end

    test "does not rename files when file operations are disabled", context do
      assert {:ok, {_applied, nil}} =
               ~q[
               defmodule |MyApp.Users do
               end
               ]
               |> rename_with_file("MyApp.Accounts", "lib/my_app/users.ex", context, false)
    end
  end

  describe "rename/4 module standard file convention" do
    test "renames a file when its path matches the standard lib convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule |MyApp.Users do
        end
      ]
        |> rename_with_file("MyApp.Accounts", "lib/my_app/users.ex", context)

      assert rename_file.new_uri == subject_uri(project, "lib/my_app/accounts.ex")
    end

    test "derives the destination from the new module using the matched standard convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule |MyApp.Users do
        end
      ]
        |> rename_with_file("Billing.Accounts", "lib/my_app/users.ex", context)

      assert rename_file.new_uri == subject_uri(project, "lib/billing/accounts.ex")
    end

    test "rejects an existing destination file", %{project: project} = context do
      destination = file_path(project, "lib/accounts.ex")
      refute File.exists?(destination)
      File.write!(destination, "defmodule Accounts do\nend\n")
      on_exit(fn -> File.rm!(destination) end)

      assert {:error, {:file_already_exists, ^destination}} =
               ~q[
               defmodule |Users do
               end
               ]
               |> rename_with_file("Accounts", "lib/users.ex", context)
    end

    test "does not emit a file rename when the conventional destination is unchanged", context do
      assert {:ok, {_applied, nil}} =
               ~q[
        defmodule |MyApp.Users do
        end
        ]
               |> rename_with_file("MyApp.USERS", "lib/my_app/users.ex", context)
    end

    test "renames a file when its path matches the standard umbrella convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule |MyApp.Users do
        end
      ]
        |> rename_with_file("MyApp.Accounts", "apps/my_app/lib/my_app/users.ex", context)

      assert rename_file.new_uri == subject_uri(project, "apps/my_app/lib/my_app/accounts.ex")
    end

    test "derives the conventional destination inside the same umbrella application",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule |Engine.CodeMod do
        end
      ]
        |> rename_with_file(
          "Engine.Refactor",
          "apps/engine/lib/engine/code_mod.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "apps/engine/lib/engine/refactor.ex")
    end

    test "renames a file when its path matches the standard test convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule |MyApp.UsersTest do
        end
      ]
        |> rename_with_file("MyApp.AccountsTest", "test/my_app/users_test.exs", context)

      assert rename_file.new_uri == subject_uri(project, "test/my_app/accounts_test.exs")
    end
  end

  describe "rename/4 module Phoenix file convention" do
    test "renames a file when its path matches the Phoenix components convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.|IconComponent do
        end
      ]
        |> rename_with_file(
          "MyAppWeb.BadgeComponent",
          "lib/my_app_web/components/icon_component.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "lib/my_app_web/components/badge_component.ex")
    end

    test "preserves the Phoenix components convention for a nested module",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.Admin.|IconComponent do
        end
      ]
        |> rename_with_file(
          "MyAppWeb.Admin.BadgeComponent",
          "lib/my_app_web/components/admin/icon_component.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "lib/my_app_web/components/admin/badge_component.ex")
    end

    test "does not duplicate a Phoenix folder present in the module name",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.Components.|Icons do
        end
      ]
        |> rename_with_file(
          "MyAppWeb.Components.Badges",
          "lib/my_app_web/components/icons.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "lib/my_app_web/components/badges.ex")
    end

    test "renames a file when its path matches the Phoenix controllers convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.|UserController do
        end
      ]
        |> rename_with_file(
          "MyAppWeb.AccountController",
          "lib/my_app_web/controllers/user_controller.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "lib/my_app_web/controllers/account_controller.ex")
    end

    test "derives the destination from the new module using the matched Phoenix convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.Admin.|UserController do
        end
      ]
        |> rename_with_file(
          "BillingWeb.AccountController",
          "lib/my_app_web/controllers/admin/user_controller.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "lib/billing_web/controllers/account_controller.ex")
    end

    test "preserves the Phoenix controllers convention for a nested module",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.UserController.|JSON do
        end
      ]
        |> rename_with_file(
          "MyAppWeb.UserController.API",
          "lib/my_app_web/controllers/user_controller/json.ex",
          context
        )

      assert rename_file.new_uri ==
               subject_uri(project, "lib/my_app_web/controllers/user_controller/api.ex")
    end

    test "renames a file when its path matches the Phoenix live convention",
         %{project: project} = context do
      {:ok, {_applied, rename_file}} =
        ~q[
        defmodule MyAppWeb.|UserLive do
        end
      ]
        |> rename_with_file("MyAppWeb.AccountLive", "lib/my_app_web/live/user_live.ex", context)

      assert rename_file.new_uri == subject_uri(project, "lib/my_app_web/live/account_live.ex")
    end
  end

  describe "rename/4 module document versions" do
    test "captures the version of an open document", context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, _document, analysis} = index(code, context)

      assert {:ok, [%Document.Changes{version: 1}]} =
               Rename.rename(analysis, position, "MyApp.Accounts")
    end

    test "keeps the version of the document the declaration was read from", context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, document, analysis} = index(code, context)
      shift_document(document, "\n")

      assert {:ok, [%Document.Changes{version: 1}]} =
               Rename.rename(analysis, position, "MyApp.Accounts")
    end

    test "omits the version for a reference loaded from disk", %{project: project} = context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, _document, analysis} = index(code, context)
      path = file_path(project, "lib/rename_version_consumer.ex")
      consumer = "defmodule Consumer do\n  alias MyApp.Users\nend\n"
      File.write!(path, consumer)
      on_exit(fn -> File.rm!(path) end)

      {:ok, entries} = Source.index(path, consumer)
      add_entries(context, entries)

      assert {:ok, changes} = Rename.rename(analysis, position, "MyApp.Accounts")
      reference_uri = Document.Path.ensure_uri(path)

      assert %Document.Changes{version: nil} =
               Enum.find(changes, &(&1.document.uri == reference_uri))
    end
  end

  describe "rename/4 module __MODULE__ references" do
    test "keeps references through __MODULE__ inside the renamed module", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
          alias __MODULE__.Query

          def current, do: __MODULE__
          def all, do: __MODULE__.Query.all()
        end
        ]
        |> rename("MyApp.Accounts", context)

      assert result == ~q[
        defmodule MyApp.Accounts do
          alias __MODULE__.Query

          def current, do: __MODULE__
          def all, do: __MODULE__.Query.all()
        end
        ]
    end

    test "renames a reference through __MODULE__ in the parent module", context do
      {:ok, result} =
        ~q[
        defmodule MyApp do
          def users, do: __MODULE__.Users.all()
        end

        defmodule |MyApp.Users do
          def all, do: :ok
        end
        ]
        |> rename("MyApp.Accounts", context)

      assert result == ~q[
        defmodule MyApp do
          def users, do: __MODULE__.Accounts.all()
        end

        defmodule MyApp.Accounts do
          def all, do: :ok
        end
        ]
    end
  end

  describe "rename/4 module protocols" do
    test "renames a protocol together with its implementations", context do
      {:ok, result} =
        ~q[
        defprotocol |MyApp.Named do
          def name(value)
        end

        defimpl MyApp.Named, for: Integer do
          def name(value), do: value
        end

        defmodule MyApp.User do
          defimpl MyApp.Named do
            def name(user), do: user
          end
        end
        ]
        |> rename("MyApp.Titled", context)

      assert result == ~q[
        defprotocol MyApp.Titled do
          def name(value)
        end

        defimpl MyApp.Titled, for: Integer do
          def name(value), do: value
        end

        defmodule MyApp.User do
          defimpl MyApp.Titled do
            def name(user), do: user
          end
        end
        ]
    end

    test "renames a protocol declared under the renamed module", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.Users do
        end

        defprotocol MyApp.Users.Named do
          def name(value)
        end

        defimpl MyApp.Users.Named, for: Integer do
          def name(value), do: value
        end
        ]
        |> rename("MyApp.Accounts", context)

      assert result == ~q[
        defmodule MyApp.Accounts do
        end

        defprotocol MyApp.Accounts.Named do
          def name(value)
        end

        defimpl MyApp.Accounts.Named, for: Integer do
          def name(value), do: value
        end
        ]
    end

    test "renames a protocol declared in another file under the renamed module",
         %{project: project} = context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, _document, analysis} = index(code, context)
      path = file_path(project, "lib/rename_protocol.ex")
      protocol = "defprotocol MyApp.Users.Named do\n  def name(value)\nend\n"
      File.write!(path, protocol)
      on_exit(fn -> File.rm!(path) end)

      {:ok, entries} = Source.index(path, protocol)
      add_entries(context, entries)

      assert {:ok, changes} = Rename.rename(analysis, position, "MyApp.Accounts")
      protocol_uri = Document.Path.ensure_uri(path)

      assert %Document.Changes{document: document, edits: edits} =
               Enum.find(changes, &(&1.document.uri == protocol_uri))

      {:ok, renamed} = Document.apply_content_changes(document, document.version + 1, edits)
      assert Document.to_string(renamed) =~ "defprotocol MyApp.Accounts.Named do"
    end

    test "renames the module a protocol is implemented for", context do
      {:ok, result} =
        ~q[
        defmodule |MyApp.User do
        end

        defimpl String.Chars, for: MyApp.User do
          def to_string(%MyApp.User{}), do: "user"
        end
        ]
        |> rename("MyApp.Member", context)

      assert result == ~q[
        defmodule MyApp.Member do
        end

        defimpl String.Chars, for: MyApp.Member do
          def to_string(%MyApp.Member{}), do: "user"
        end
        ]
    end
  end

  describe "rename/4 module stale references" do
    test "returns stale_reference error when a reference moved since indexing", context do
      code = ~q[
        defmodule |MyApp.Users do
        end

        defmodule MyApp.Accounts do
          alias MyApp.Users
        end
      ]

      {position, code} = pop_cursor(code)
      {:ok, document, _analysis} = index(code, context)

      replace_document(
        document,
        String.replace(code, "defmodule MyApp.Accounts", "# padding\n\ndefmodule MyApp.Accounts")
      )

      {:ok, _document, analysis} = Document.Store.fetch(document.uri, :analysis)

      assert {:error, {:stale_reference, path, %Document.Range{} = range}} =
               Rename.rename(analysis, position, "MyApp.Members")

      assert path == document.path
      assert range.start.line == 5
    end

    test "returns stale_reference error when the index does not know the declaration",
         context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, document, analysis} = index(code, context)
      patch(Engine.ManagerApi, :search_store_exact, {:ok, []})

      assert {:error, {:stale_reference, path, %Document.Range{}}} =
               Rename.rename(analysis, position, "MyApp.Accounts")

      assert path == document.path
    end

    test "returns stale_reference error when a file with a reference cannot be parsed",
         %{project: project} = context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, _document, analysis} = index(code, context)

      path =
        project
        |> file_path("lib/rename_unparsable_consumer.ex")
        |> Document.Path.ensure_uri()
        |> Document.Path.ensure_path()

      {:ok, entries} = Source.index(path, "defmodule Consumer do\n  alias MyApp.Users\nend\n")
      add_entries(context, entries)
      File.write!(path, "defmodule Consumer do\n  alias MyApp.Users\n")
      on_exit(fn -> File.rm!(path) end)

      assert {:error, {:stale_reference, ^path, %Document.Range{}}} =
               Rename.rename(analysis, position, "MyApp.Accounts")
    end

    test "leaves out a reference when its file is gone", %{project: project} = context do
      {position, code} =
        pop_cursor(~q[
        defmodule |MyApp.Users do
        end
        ])

      {:ok, document, analysis} = index(code, context)
      path = file_path(project, "lib/rename_missing_consumer.ex")
      {:ok, entries} = Source.index(path, "defmodule Consumer do\n  alias MyApp.Users\nend\n")
      add_entries(context, entries)

      assert {:ok, [%Document.Changes{} = changes]} =
               Rename.rename(analysis, position, "MyApp.Accounts")

      assert changes.document.uri == document.uri
    end
  end

  defp patch_prefix_search(project, result) do
    patch(Engine.ManagerApi, :search_store_prefix, fn ^project, _, _ -> result end)
  end

  defp prepare(code, context) do
    with {position, code} <- pop_cursor(code),
         {:ok, _document, analysis} <- index(code, context) do
      Rename.prepare(analysis, position)
    end
  end

  defp rename(code, new_name, context) do
    with {position, code} <- pop_cursor(code),
         {:ok, document, analysis} <- index(code, context),
         {:ok, results} <- Rename.rename(analysis, position, new_name) do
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

  defp rename_with_file(code, new_name, path, context, rename_files? \\ true) do
    with {position, text} <- pop_cursor(code),
         {:ok, document, analysis} <- index(text, context, subject_uri(context.project, path)),
         {:ok, document_changes} <- Rename.rename(analysis, position, new_name, rename_files?) do
      edits = Enum.flat_map(document_changes, & &1.edits)
      {:ok, edited} = Document.apply_content_changes(document, document.version + 1, edits)
      rename_file = document_changes |> Enum.map(& &1.rename_file) |> List.first()

      {:ok, {Document.to_string(edited), rename_file}}
    end
  end

  defp index(code, %{project: project, store: store}, uri \\ nil) do
    uri = uri || module_uri(project)

    with :ok <- Document.Store.open(uri, code, 1),
         {:ok, document, analysis} <- Document.Store.fetch(uri, :analysis),
         {:ok, entries} <- Source.index(document.path, code) do
      ProcessCache.clear_keys()
      Agent.update(store, fn _ -> entries end)
      :ok = Sqlite.replace_all(project, entries)
      {:ok, document, analysis}
    end
  end

  defp add_entries(%{project: project, store: store}, entries) do
    merged =
      Agent.get_and_update(store, fn existing -> {entries ++ existing, entries ++ existing} end)

    :ok = Sqlite.replace_all(project, merged)
  end

  defp constraint_pair(constraints) do
    {Keyword.get(constraints, :type, :_), Keyword.get(constraints, :subtype, :_)}
  end

  defp module_uri(project) do
    project
    |> file_path(Path.join("lib", "my_module.ex"))
    |> Document.Path.ensure_uri()
  end

  defp subject_uri(project, path) do
    project
    |> file_path(path)
    |> Document.Path.ensure_uri()
  end
end
