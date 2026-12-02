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
