defmodule Expert.CodeIntelligence.CompletionTest do
  use Expert.Test.Expert.CompletionCase
  use Patch

  alias Expert.CodeIntelligence.Completion.SortScope
  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Expert.Search.Indexer
  alias Expert.Search.Store
  alias Forge.Completion.Candidate
  alias Forge.Project
  alias GenLSP.Enumerations.CompletionItemKind
  alias GenLSP.Structures.CompletionItem
  alias GenLSP.Structures.CompletionList

  setup %{project: project} do
    project = %{project | project_module: Project}
    {:ok, project: project}
  end

  test "ensure completion works for project", %{project: project} do
    refute [] == complete(project, "Project.|")
  end

  test "prefers an integration item over an ordinary item with the same label", %{
    project: project
  } do
    contextual = %Candidate.Generic{label: "where", kind: :field}
    ordinary = %Candidate.Generic{label: "where", kind: :function}

    patch(SemanticMetadata, :complete, %Result{
      mode: :augment,
      candidates: [contextual],
      incomplete?: true
    })

    patch(EngineApi, :complete, {[ordinary], []})

    assert [%CompletionItem{label: "where", kind: kind}] = complete(project, "w|")
    assert kind == CompletionItemKind.field()
  end

  test "includes the items of semantic metadata when a slash triggers them", %{project: project} do
    path = %Candidate.Generic{label: "/users", kind: :reference}
    patch(SemanticMetadata, :complete, %Result{mode: :augment, candidates: [path]})

    assert [%CompletionItem{label: "/users"}] =
             complete(project, ~S(~p"/|"), trigger_character: "/")
  end

  describe "code that isn't compiled" do
    setup %{project: project} do
      path = project |> Project.root_path() |> Path.join("lib/draft.ex")

      source = ~q"""
      defmodule Project.Draft do
        defstruct [:title]

        def publish(draft, at), do: {draft, at}
        def publish(other, _at), do: other
        defp hidden(draft), do: draft
        defdelegate count(titles), to: Enum

        defmodule Nested do
          def publish(nested), do: nested
        end
      end
      """

      {:ok, entries} = Indexer.Source.index(path, source)
      :ok = Store.insert(project, entries)
      on_exit(fn -> Store.clear(project, path) end)
    end

    test "suggests the public functions of the module", %{project: project} do
      labels = for item <- complete(project, "Project.Draft.pub|"), do: item.label
      assert labels == ["publish(draft, at)"]

      assert [] = complete(project, "Project.Draft.hid|")
      assert [%{label: "count(titles)"}] = complete(project, "Project.Draft.cou|")
    end

    test "suggests modules and functions with the typed letters in order", %{
      project: project
    } do
      labels = fn text -> for item <- complete(project, text), do: item.label end

      assert "Draft" in labels.("Project.Dft|")
      assert labels.("Project.Draft.pbl|") == ["publish(draft, at)"]
      assert labels.("Project.Draft.bl|") == []
      assert labels.("&Project.Draft.publish/|") == ["publish/2", "publish(draft, at)"]
      assert labels.("&Project.Draft.pub/|") == []
    end

    test "suggests the functions of the module for another clause", %{project: project} do
      labels = fn text ->
        source = "defmodule Project.Draft do\n  #{text}\nend"
        for %{label: label} <- complete(project, source), label =~ "(draft)", do: label
      end

      assert labels.("defp hid|") == ["hidden(draft)"]
      assert labels.("hid|") == []
      assert labels.("@value hid|") == []
    end

    test "suggests the module as a struct", %{project: project} do
      assert [item] = complete(project, "%Project.Dra|")
      assert item.label == "Draft"
    end

    test "suggests the nested modules", %{project: project} do
      assert {:ok, item} =
               project
               |> complete("Project.Draft.|")
               |> fetch_completion(kind: CompletionItemKind.module())

      assert item.label == "Nested"
    end
  end

  describe "single character atom completions" do
    test "complete elixir modules", %{project: project} do
      assert [_ | _] = completions = complete(project, "E|")

      for completion <- completions do
        assert completion.kind == CompletionItemKind.module()
      end
    end

    test "ignore erlang modules", %{project: project} do
      assert [] == complete(project, ":e|")
    end
  end

  describe "ignoring things" do
    test "returns an incomplete completion list when the context is empty", %{project: project} do
      assert %CompletionList{is_incomplete: true, items: []} =
               complete(project, " ", as_list: false)
    end

    test "returns no completions in a comment at the beginning of a line", %{project: project} do
      assert [] == complete(project, "# IO.in|")
    end

    test "returns no completions in a comment at the end of a line", %{project: project} do
      assert [] == complete(project, "IO.inspe # IO.in|")
    end

    test "returns no completions when a slash triggers them in code", %{project: project} do
      assert [] = complete(project, "10 /|", trigger_character: "/")
      assert [] = complete(project, "&inspect/|", trigger_character: "/")
    end

    test "returns no completions in double quoted strings", %{project: project} do
      assert [] = complete(project, ~S/"IO.in|"/)
    end

    test "returns no completions inside heredocs", %{project: project} do
      assert [] = complete(project, ~S/
      """
      This is my heredoc
      It does not IO.in|
      """
     /)
    end

    test "returns no completions inside lowercase sigils", %{project: project} do
      assert [] = complete(project, ~S/~s[ IO.in|]/)
    end

    test "returns no completions inside uppercase sigils", %{project: project} do
      assert [] = complete(project, ~S/~S[ IO.in|]/)
    end

    test "returns no completions inside multi-letter sigils", %{project: project} do
      assert [] = complete(project, ~S/~SIGIL[ IO.in|]/)
    end

    test "returns no completions for the name of a multi-letter sigil", %{project: project} do
      assert [] = complete(project, "~IO|")
      assert [] = complete(project, "foo(~IO|")
    end

    test "returns completions after an operator that ends with a tilde", %{project: project} do
      assert [%{label: "IO"} | _] = complete(project, "foo =~IO|")
    end

    test "returns completions after a sigil inside interpolation", %{project: project} do
      source = ~q[
        "#{~s(hello)}"
        IO|
      ]

      assert [%{label: "IO"} | _] = complete(project, source)
    end

    test "returns completions inside HEEx templates", %{project: project} do
      source = ~q[
        defmodule MyComponent do
          import Phoenix.Component

          def render(assigns) do
            ~H"""
            <div>{IO.in|}</div>
            """
          end
        end
      ]

      assert [_ | _] = complete(project, source)
    end

    test "returns no completions inside a ~H sigil that is not the HEEx sigil", %{
      project: project
    } do
      source = ~q[
        defmodule MyComponent do
          def sigil_H(string, _modifiers), do: string

          def render(assigns) do
            ~H"""
            <div>{IO.in|}</div>
            """
          end
        end
      ]

      assert [] = complete(project, source)
    end

    test "only modules that are behaviours are completed in an @impl", %{project: project} do
      assert [behaviour] = complete(project, "@impl U|")
      assert behaviour.label == "Unary"
      assert behaviour.kind == CompletionItemKind.module()
    end
  end

  describe "do/end" do
    test "returns do/end when the last token is 'do'", %{project: project} do
      assert [completion] = complete(project, "for a <- something do|")
      assert completion.label == "do/end block"
    end

    test "returns do/end when the last token is 'd'", %{project: project} do
      assert [completion] = complete(project, "for a <- something d|")
      assert completion.label == "do/end block"
    end
  end

  test "suggests names in scope when the typed word is also a keyword", %{project: project} do
    source = ~q[
      def run(input) do
        IO.puts(in|
    ]

    assert {:ok, _item} = project |> complete(source) |> fetch_completion(label: "input")
  end

  describe "sorting dunder function/macro completions" do
    test "dunder functions are sorted last in their sort scope", %{project: project} do
      {:ok, completion} =
        project
        |> complete("Project.Structs.User.|")
        |> fetch_completion("__struct__()")

      %CompletionItem{
        sort_text: sort_text
      } = completion

      assert sort_text =~ SortScope.remote(false, 9)
    end

    test "dunder macros are sorted last in their scope", %{project: project} do
      {:ok, completion} =
        project
        |> complete("Project.__dunder_macro__|")
        |> fetch_completion("__dunder_macro__")

      %CompletionItem{
        sort_text: sort_text
      } = completion

      assert sort_text =~ SortScope.remote(false, 9)
    end

    test "typespecs with no origin are completed", %{project: project} do
      candidate = %Candidate.Typespec{
        argument_names: [],
        metadata: %{builtin: true},
        arity: 0,
        name: "any",
        origin: nil
      }

      patch(EngineApi, :complete, {[candidate], []})

      [completion] = complete(project, " @type a|")
      assert completion.label == "any()"
    end

    test "types are completed in callbacks", %{project: project} do
      assert {:ok, _item} =
               project
               |> complete("@callback route(record :: s|")
               |> fetch_completion(label: "struct()")
    end

    test "typespecs with no full_name are completed", %{project: project} do
      candidate = %Candidate.Struct{full_name: nil, metadata: %{}, name: "Struct"}
      patch(EngineApi, :complete, {[candidate], []})

      [completion] = complete(project, " %Stru|")
      assert completion.label == "Struct"
    end

    test "the keys of a map have higher completion priority than modules", %{project: project} do
      key = %Candidate.Generic{label: ":theme", kind: :enum_member}
      module = %Candidate.Module{name: ":thoas", full_name: ":thoas", metadata: %{}}
      patch(EngineApi, :complete, {[module, key], []})

      assert ["settings[:theme]", "settings[:thoas]"] =
               project
               |> complete("settings[:th|]")
               |> Enum.sort_by(& &1.sort_text)
               |> Enum.map(&apply_completion/1)
    end

    test "functions that reject the piped value have lower completion priority", %{
      project: project
    } do
      function = %Candidate.Function{origin: "URI", type: :function, arity: 1}
      encode = %{function | name: "encode", metadata: %{returns: "binary()", rejects_piped: true}}
      to_string = %{function | name: "to_string", metadata: %{}}
      patch(EngineApi, :complete, {[encode, to_string], []})

      assert [to_string, encode] =
               project |> complete("uri |> URI.|") |> Enum.sort_by(& &1.sort_text)

      assert to_string.detail == "(function)"
      assert encode.detail == "(function) -> binary()"
    end
  end

  def with_all_completion_candidates(_) do
    name = "Foo"
    full_name = "Project"

    all_completions = [
      %Candidate.Behaviour{name: "#{name}-behaviour", full_name: full_name},
      %Candidate.BitstringOption{name: "#{name}-bitstring", type: "integer"},
      %Candidate.Callback{
        name: "#{name}-callback",
        origin: full_name,
        argument_names: [],
        metadata: %{},
        arity: 0
      },
      %Candidate.Function{
        name: "my_func",
        origin: full_name,
        argument_names: [],
        metadata: %{},
        arity: 0
      },
      %Candidate.Macro{
        name: "my_macro",
        origin: full_name,
        argument_names: [],
        metadata: %{},
        arity: 0
      },
      %Candidate.Module{name: "#{name}-module", full_name: full_name},
      %Candidate.Module{name: "#{name}-submodule", full_name: "#{full_name}.Bar"},
      %Candidate.ModuleAttribute{name: "#{name}-module-attribute"},
      %Candidate.Protocol{name: "#{name}-protocol", full_name: full_name},
      %Candidate.Struct{name: "#{name}-struct", full_name: full_name},
      %Candidate.StructField{name: "#{name}-struct-field", origin: full_name},
      %Candidate.Typespec{
        name: "#{name}-typespec",
        origin: full_name,
        argument_names: ["value"],
        arity: 1,
        metadata: %{}
      },
      %Candidate.Variable{name: "#{name}-variable"}
    ]

    patch(EngineApi, :complete, {all_completions, []})
    :ok
  end

  describe "context aware inclusions and exclusions" do
    setup [:with_all_completion_candidates]

    test "only modules and module-like completions are returned in an alias", %{project: project} do
      completions = complete(project, "alias Foo.")

      for completion <- complete(project, "alias Foo.") do
        module_kind = CompletionItemKind.module()
        assert %_{kind: ^module_kind} = completion
      end

      assert {:ok, _} = fetch_completion(completions, label: "Foo-behaviour")
      assert {:ok, _} = fetch_completion(completions, label: "Foo-module")
      assert {:ok, _} = fetch_completion(completions, label: "Foo-protocol")
      assert {:ok, _} = fetch_completion(completions, label: "Foo-struct")
    end

    test "only modules, typespecs and module attributes are returned in types", %{
      project: project
    } do
      completions =
        for completion <- complete(project, "@spec F"), into: MapSet.new() do
          completion.label
        end

      assert "Foo-behaviour" in completions
      assert "Foo-module" in completions
      assert "Foo-module-attribute" in completions
      assert "Foo-protocol" in completions
      assert "Foo-struct" in completions
      assert "Foo-submodule" in completions
      assert "Foo-typespec(value)" in completions
      assert Enum.count(completions) == 7
    end

    test "modules are sorted before functions", %{project: project} do
      code = ~q[
        def in_function do
          Foo.|
        end
      ]

      completions =
        project
        |> complete(code)
        |> Enum.sort_by(& &1.sort_text)

      module_index = Enum.find_index(completions, &(&1.label == "Foo-module"))
      behaviour_index = Enum.find_index(completions, &(&1.label == "Foo-behaviour"))
      submodule_index = Enum.find_index(completions, &(&1.label == "Foo-submodule"))

      function_index = Enum.find_index(completions, &(&1.label == "my_function()"))
      macro_index = Enum.find_index(completions, &(&1.label == "my_macro()"))
      callback_index = Enum.find_index(completions, &(&1.label == "Foo-callback()"))

      assert submodule_index < function_index
      assert submodule_index < macro_index
      assert submodule_index < callback_index

      assert module_index < function_index
      assert module_index < macro_index
      assert module_index < callback_index

      assert behaviour_index < function_index
      assert behaviour_index < macro_index
      assert behaviour_index < callback_index
    end
  end
end
