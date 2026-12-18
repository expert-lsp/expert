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

  defp index(code, %{project: project, store: store}) do
    uri = module_uri(project)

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
end
