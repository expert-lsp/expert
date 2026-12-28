defmodule Expert.CodeIntelligence.ReferencesTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.CodeSigil
  import Forge.Test.CursorSupport
  import Forge.Test.Fixtures
  import Forge.Test.RangeSupport

  alias Expert.EngineApi
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store
  alias Forge.Document
  alias Forge.Document.Location
  alias Forge.Document.Position
  alias Forge.Document.Range

  setup do
    project = project()
    test_pid = self()

    Engine.set_project(project)
    start_supervised!({Expert.Project.Store, []})
    patch(Store, :modules, fn ^project -> [] end)
    start_supervised!({ModuleRegistry, project})

    patch(EngineApi, :call, fn ^project, Engine, :resolve_entity, [analysis, position] ->
      send(test_pid, {:engine_resolve_entity, position})
      Engine.CodeIntelligence.Entity.resolve(analysis, position)
    end)

    {:ok, store} = Agent.start_link(fn -> [] end)

    start_supervised!(Document.Store)
    start_supervised!(Engine.Dispatch)

    patch(Store, :replace, fn ^project, entries ->
      Agent.update(store, fn _ -> entries end)
      :ok
    end)

    patch(Engine.ManagerApi, :search_store_exact, fn ^project, subject, constraints ->
      {:ok, query_entries(store, subject, constraints, :exact)}
    end)

    patch(Engine.ManagerApi, :search_store_prefix, fn ^project, subject, constraints ->
      {:ok, query_entries(store, subject, constraints, :prefix)}
    end)

    patch(Expert.Search.Store, :exact, fn ^project, subject, constraints ->
      {:ok, query_entries(store, subject, constraints, :exact)}
    end)

    patch(Expert.Search.Store, :prefix, fn ^project, subject, constraints ->
      {:ok, query_entries(store, subject, constraints, :prefix)}
    end)

    {:ok, project: project}
  end

  defp query_entries(store, subject, constraints, match_type) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)
    subject = format_subject(subject)

    store
    |> Agent.get(& &1)
    |> Enum.filter(fn entry ->
      matches_constraint?(entry.type, type) and matches_constraint?(entry.subtype, subtype) and
        matches_subject?(format_subject(entry.subject), subject, match_type)
    end)
  end

  defp matches_subject?(entry_subject, subject, :exact), do: entry_subject == subject

  defp matches_subject?(entry_subject, subject, :prefix),
    do: String.starts_with?(entry_subject, subject)

  defp matches_constraint?(_value, :_), do: true
  defp matches_constraint?(value, value), do: true
  defp matches_constraint?(_, _), do: false

  defp format_subject(subject) when is_atom(subject), do: Forge.Formats.module(subject)
  defp format_subject(subject) when is_binary(subject), do: subject
  defp format_subject(subject), do: to_string(subject)

  defp module_uri(project) do
    project
    |> file_path(Path.join("lib", "my_module.ex"))
    |> Document.Path.ensure_uri()
  end

  defp project_module(project, content) do
    uri = module_uri(project)

    with :ok <- Document.Store.open(uri, content, 1) do
      Document.Store.fetch(uri)
    end
  end

  describe "function references" do
    test "are found inside public functions", %{project: project} do
      code = ~q/
        defmodule Functions do
          def func(x), do: Enum.map(x, & &1 + 1)
        end
      /
      assert [%Location{} = location] = references(project, "Enum.map|(a, b)", code)
      assert decorate(code, location.range) =~ "def func(x), do: «Enum.map(x, & &1 + 1)»"
    end

    test "are found inside private functions", %{project: project} do
      code = ~q/
        defmodule Functions do
          defp func(x), do: Enum.map(x, & &1 + 1)
        end
      /
      assert [%Location{} = location] = references(project, "Enum.map|(a, b)", code)
      assert decorate(code, location.range) =~ "defp func(x), do: «Enum.map(x, & &1 + 1)»"
    end

    test "are found in aliased functions", %{project: project} do
      code = ~q/
        defmodule Functions do
          alias Enum, as: E
          defp func(x), do: E.map(x, & &1 + 1)
        end
      /
      assert [%Location{} = location] = references(project, "Enum.map|(a, b)", code)
      assert decorate(code, location.range) =~ "defp func(x), do: «E.map(x, & &1 + 1)»"
    end

    test "are found in imported functions", %{project: project} do
      code = ~q/
        defmodule Functions do
          import Enum, only: [map: 2]
          defp func(x), do: map(x, & &1 + 1)
        end
      /
      assert [%Location{} = location] = references(project, "Enum.map|(a, b)", code)
      assert decorate(code, location.range) =~ "defp func(x), do: «map(x, & &1 + 1)»"
    end

    test "are found when imported through use", %{project: project} do
      code = ~q/
        defmodule ReferencesUseImports.B do
          def foo, do: :ok
        end

        defmodule ReferencesUseImports.A do
          defmacro __using__(ast) do
            quote do
              import ReferencesUseImports.B
              unquote(ast)
            end
          end
        end

        defmodule ReferencesUseImports do
          use ReferencesUseImports.A

          def call, do: foo()
        end
      /

      modules = for {module, _bytecode} <- Code.compile_string(code), do: module

      on_exit(fn ->
        Enum.each(modules, fn module ->
          :code.purge(module)
          :code.delete(module)
        end)
      end)

      assert [%Location{} = location] = references(project, "ReferencesUseImports.B.foo|()", code)
      assert decorate(code, location.range) =~ "def call, do: «foo()»"
    end

    test "are found in local functions", %{project: project} do
      code = ~q/
        defmodule Functions do
          def do_map(a, b), do: Enum.map(a, b)

          def func(x), do: do_map(x, & &1 + 1)

        end
      /
      assert [%Location{} = location] = references(project, "Functions.do_map|(a, b)", code)
      assert decorate(code, location.range) =~ "def func(x), do: «do_map(x, & &1 + 1)»"
    end

    test "finds local and remote calls to the same function", %{project: project} do
      referenced = ~q/
        defmodule Functions do
          def do_map|(a, b), do: Enum.map(a, b)

          def local_call(x), do: do_map(x, & &1 + 1)
        end

        defmodule Caller do
          def remote_call(x), do: Functions.do_map(x, & &1 + 1)
        end
      /

      {_, code} = pop_cursor(referenced)

      references = references(project, referenced, code)

      assert [local, remote] = Enum.sort_by(references, & &1.range.start.line)
      assert decorate(code, local.range) =~ "def local_call(x), do: «do_map(x, & &1 + 1)»"

      assert decorate(code, remote.range) =~
               "def remote_call(x), do: «Functions.do_map(x, & &1 + 1)»"
    end

    test "are found in function definitions with optional arguments", %{project: project} do
      referenced = ~q/
      defmodule Functions do
        def do_map|(a, b, c \\ 3), do: {a, b, c}
        def func(x), do: do_map(x, 3, 5)
        def func2(x), do: do_map(x, 3)
      end
      /

      {_, code} = pop_cursor(referenced)

      references = references(project, referenced, code)
      assert [first, second] = Enum.sort_by(references, & &1.range.start.line)
      assert decorate(code, first.range) =~ "  def func(x), do: «do_map(x, 3, 5)»"
      assert decorate(code, second.range) =~ "  def func2(x), do: «do_map(x, 3)»"
    end

    test "include calls made through __MODULE__", %{project: project} do
      referenced = ~q/
        defmodule Functions do
          def do_map|(a, b), do: a + b

          def func(x), do: __MODULE__.do_map(x, 1)
        end
      /

      {_, code} = pop_cursor(referenced)

      assert [reference] = references(project, referenced, code)
      assert decorate(code, reference.range) =~ "def func(x), do: «__MODULE__.do_map(x, 1)»"
    end
  end

  describe "function references and renameable mentions" do
    test "exclude the function name in a spec", %{project: project} do
      referenced = ~q/
        defmodule Functions do
          @spec do_map|(integer(), integer()) :: integer()
          def do_map(a, b), do: a + b

          def func(x), do: do_map(x, 1)
        end
      /

      {_, code} = pop_cursor(referenced)

      assert [reference] = references(project, referenced, code)
      assert decorate(code, reference.range) =~ "def func(x), do: «do_map(x, 1)»"
    end

    test "exclude names in import lists", %{project: project} do
      referenced = ~q/
        defmodule Helpers do
          def do_map|(a, b), do: a + b
        end

        defmodule Caller do
          import Helpers, only: [do_map: 2]

          def func(x), do: Helpers.do_map(x, 1)
        end
      /

      {_, code} = pop_cursor(referenced)

      assert [reference] = references(project, referenced, code)
      assert decorate(code, reference.range) =~ "def func(x), do: «Helpers.do_map(x, 1)»"
    end

    test "include calls made through __MODULE__", %{project: project} do
      referenced = ~q/
        defmodule Functions do
          def do_map|(a, b), do: a + b

          def func(x), do: __MODULE__.do_map(x, 1)
        end
      /

      {_, code} = pop_cursor(referenced)

      assert [reference] = references(project, referenced, code)
      assert decorate(code, reference.range) =~ "def func(x), do: «__MODULE__.do_map(x, 1)»"
    end
  end

  describe "references in HEEx templates" do
    test "are found in ~H code", %{project: project} do
      code = ~q[
        defmodule Page do
          def label(value), do: value

          def render(assigns) do
            ~H"""
            <p class={label(@kind)}>
              {label(@title)}
            </p>
            """
          end
        end
      ]

      assert [first, second] = references(project, "Page.label|(value)", code)
      assert decorate(code, first.range) =~ "class={«label(@kind)»}"
      assert decorate(code, second.range) =~ "{«label(@title)»}"
    end
  end

  describe "module references" do
    test "are found in an alias", %{project: project} do
      code = ~q[
        defmodule ReferencesInAlias do
          alias ReferencedModule
        end
      ]

      assert [%Location{} = location] = references(project, "ReferencedModule|", code)
      assert decorate(code, location.range) =~ ~s[alias «ReferencedModule»]
    end

    test "are found in a module attribute", %{project: project} do
      code = ~q[
        defmodule ReferenceInAttribute do
          @attr ReferencedModule
        end
      ]

      assert [%Location{} = location] = references(project, "ReferencedModule|", code)
      assert decorate(code, location.range) =~ ~s[@attr «ReferencedModule»]
    end

    test "are found in a variable", %{project: project} do
      code = ~q[
        some_module = ReferencedModule
      ]

      assert [%Location{} = location] = references(project, "ReferencedModule|", code)
      assert decorate(code, location.range) =~ ~s[some_module = «ReferencedModule»]
    end

    test "are found in a function's parameters", %{project: project} do
      code = ~q[
        def some_fn(ReferencedModule) do
        end
      ]

      assert [%Location{} = location] = references(project, "ReferencedModule|", code)
      assert decorate(code, location.range) =~ ~s[def some_fn(«ReferencedModule») do]
    end

    test "includes struct definitions", %{project: project} do
      code = ~q[
        %ReferencedModule{} = something_else
      ]

      assert [%Location{} = location] = references(project, "ReferencedModule|", code)
      assert decorate(code, location.range) =~ ~s[%«ReferencedModule»{} = something_else]
    end

    test "includes definitions if the parameter is true", %{project: project} do
      code = ~q[
        defmodule DefinedModule do
        end

        defmodule OtherModule do
          @attr DefinedModule
        end
      ]

      assert [location_1, location_2] = references(project, "DefinedModule|", code, true)
      assert decorate(code, location_1.range) =~ ~s[defmodule «DefinedModule» do]
      assert decorate(code, location_2.range) =~ ~s[@attr «DefinedModule»]
    end
  end

  describe "struct references" do
    test "includes their definition if the parameter is true", %{project: project} do
      code = ~q(
      defmodule Struct do
        defstruct [:field]
      end
      )

      assert [location] = references(project, "%Struct|{}", code, true)
      assert decorate(code, location.range) =~ "«defstruct [:field]»"
    end

    test "includes references if defstruct is selected", %{project: project} do
      code = ~q[
        defmodule UsesStruct do
          def something(%Struct{}) do
          end
        end
      ]

      selector = ~q(
      defmodule Struct do
        defstruc|t [:name, :value]
      end
      )
      assert [location] = references(project, selector, code)
      assert decorate(code, location.range) =~ "def something(«%Struct{}») do"
    end

    test "excludes their definition", %{project: project} do
      code = ~q(
      defmodule Struct do
        defstruct [:field]
      end
      )

      assert [] = references(project, "%Struct|{}", code)
    end
  end

  describe "module attribute references" do
    test "are found in a module", %{project: project} do
      code = ~q[
      defmodule Refs do
        @attr 3

        def fun(@attr), do: true
      end
      ]

      query = ~q[
      defmodule Refs do
        @att|r 3
      end

      ]

      assert [reference] = references(project, query, code)
      assert decorate(code, reference.range) =~ "  def fun(«@attr»), do: true"
    end

    test "includes definitions if the parameter is true", %{project: project} do
      code = ~q[
      defmodule Refs do
        @attr 3

        def fun(@attr), do: true
      end
      ]

      query = ~q[
      defmodule Refs do
        @att|r 3
      end

      ]

      assert [definition, reference] = references(project, query, code, true)
      assert decorate(code, definition.range) =~ "«@attr 3»"
      assert decorate(code, reference.range) =~ "  def fun(«@attr»), do: true"
    end
  end

  describe "variable references" do
    test "are found in a function body", %{project: project} do
      query = ~S[
        def my_fun do
          first| = 4
          y = first * 2
          z = y * 3 + first
        end
      ]

      {_, code} = pop_cursor(query)

      assert [ref_1, ref_2] = references(project, query, code)
      refute_receive {:engine_resolve_entity, _}

      assert decorate(code, ref_1.range) =~ "  y = «first» * 2"
      assert decorate(code, ref_2.range) =~ "  z = y * 3 + «first»"
    end

    test "can include definitions", %{project: project} do
      query = ~S[
        def my_fun do
          first = 4
          y = first| * 2
          z = y * 3 + first
        end
      ]

      {_, code} = pop_cursor(query)

      assert [definition, _ref_1, _ref_2] = references(project, query, code, true)
      refute_receive {:engine_resolve_entity, _}
      assert decorate(code, definition.range) =~ "  «first» = 4"
    end
  end

  describe "unsupported entities" do
    test "returns an empty list for plain atoms", %{project: project} do
      query = ~S[
        defmodule MyModule do
          def my_fun do
            :stub_create_consent|
          end
        end
      ]

      {_, code} = pop_cursor(query)

      assert [] == references(project, query, code)
    end
  end

  describe "references through semantic metadata" do
    test "follow the entity that a resolve handler names at the cursor", %{project: project} do
      code = ~q[
        defmodule MyWeb.Pages do
          def controller, do: MyWeb.PageController
        end
      ]

      entity = {:module, MyWeb.PageController}
      patch(Expert.Integrations.SemanticMetadata, :resolve, {:entity, entity, nil})

      assert [location] = references(project, ~S[get "/", PageController|, :index], code)
      assert decorate(code, location.range) =~ "do: «MyWeb.PageController»"
      refute_received {:engine_resolve_entity, _position}
    end

    test "list a location that the index and a references handler both give once", %{
      project: project
    } do
      code = ~q[
        defmodule Referencing do
          @attr ReferencedModule
        end
      ]

      document = Document.new(module_uri(project), code, 1)
      indexed = Range.new(Position.new(document, 2, 9), Position.new(document, 2, 25))
      provided = Range.new(Position.new(document, 1, 11), Position.new(document, 1, 22))

      patch(Expert.Integrations.SemanticMetadata, :references, fn ^project,
                                                                  {:module, ReferencedModule} ->
        [Location.new(indexed, document.uri), Location.new(provided, document.uri)]
      end)

      assert [first, second] = references(project, "ReferencedModule|", code)
      assert decorate(code, first.range) =~ "@attr «ReferencedModule»"
      assert decorate(code, second.range) =~ "defmodule «Referencing» do"
    end
  end

  defp references(project, referenced, code, include_definitions? \\ false) do
    with {position, referenced} <- pop_cursor(referenced, as: :document),
         {:ok, document} <- project_module(project, code),
         {:ok, entries} <- Source.index(document.path, code),
         :ok <- Store.replace(project, entries) do
      Expert.CodeIntelligence.References.references(
        project,
        Forge.Ast.analyze(referenced),
        position,
        include_definitions?
      )
    end
  end
end
