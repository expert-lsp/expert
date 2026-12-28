defmodule Expert.Test.SemanticMetadataCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Indexer
  alias Expert.Search.Indexer.BeamFile
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Indexer.Source
  alias Expert.Search.Store
  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.Test.CursorSupport
  alias Forge.Test.Fixtures

  using do
    quote do
      use Patch

      import Forge.Test.CursorSupport
      import Forge.Test.Fixtures
      import unquote(__MODULE__)

      setup do
        {:ok, _} = Application.ensure_all_started(:briefly)
        {:ok, root} = Briefly.create(directory: true)
        project = root |> Forge.Document.Path.to_uri() |> Forge.Project.new()
        start_supervised!({Task.Supervisor, name: :expert_task_queue})
        start_supervised!({Expert.Project.Store, []})

        start_supervised!(
          {Sqlite, [project, runtime_versions: %{erlang: "test-erlang", elixir: "test-elixir"}]}
        )

        start_supervised!({Store, [project, Sqlite]})
        {:ok, supervisor} = ExUnit.fetch_test_supervisor()
        # Delete the directory after the supervised SQLite connection has closed.
        :ok = Briefly.give_away(root, supervisor)
        :ok = Store.enable(project)
        start_supervised!({ModuleRegistry, project})

        start_supervised!({Engine.CodeMod.Format.Cache, project: project})

        patch(EngineApi, :call, fn
          ^project, Analysis, :cursor_env, arguments -> apply(Analysis, :cursor_env, arguments)
          ^project, Engine, :callables, arguments -> apply(Engine, :callables, arguments)
          ^project, Engine, :print_atoms, arguments -> apply(Engine, :print_atoms, arguments)
        end)

        {:ok, project: project}
      end
    end
  end

  def put_documents(project, documents) do
    module = unique_module("Metadata")

    entries =
      for {document, index} <- documents |> decode_documents() |> Enum.with_index(),
          entry <-
            Indexer.entries(Fixtures.file_path(project, "lib.ex"), "#{module}/#{index}", document),
          do: entry

    Store.insert(project, entries)
  end

  def decode_documents(documents) do
    [
      elixir_semantic_metadata:
        for(document <- documents, do: {:elixir_semantic_metadata_v1, document})
    ]
    |> :erlang.term_to_binary()
    |> Indexer.decode()
  end

  def query_document(data \\ []) do
    %{
      contexts: [%{mfa: {My.Query, :from, 2}, argument: 1, scope: :query_options}],
      scopes: %{
        query_options: %{
          entries: [
            %{kind: :keyword, name: :where, value_scope: :expressions},
            %{kind: :keyword, name: :limit}
          ]
        },
        expressions: %{
          entries: [
            %{
              kind: :function,
              mfa: {My.Query.API, :coalesce, 2},
              doc: "Returns the first non-null value."
            }
          ],
          data: data
        }
      }
    }
  end

  def index_source(project, path, source) do
    {:ok, entries} = Source.index(path, source)
    Store.insert(project, entries)
  end

  def register_beam!(project, dir, source) do
    {module, beam_path} = compile_beam!(dir, source)
    {:ok, name, exports, _debug_info} = beam_path |> File.read!() |> BeamFile.read()
    :ok = ModuleRegistry.put(project, name, beam_path, nil, exports)
    module
  end

  defp compile_beam!(dir, source) do
    path = Path.join(dir, "source.ex")
    File.write!(path, source)
    options = Code.compiler_options()
    Code.compiler_options(docs: true)
    ExUnit.Callbacks.on_exit(fn -> Code.compiler_options(options) end)

    {:ok, [module], %{compile_warnings: [], runtime_warnings: []}} =
      Kernel.ParallelCompiler.compile_to_path([path], dir, return_diagnostics: true)

    unload(module)
    {module, Path.join(dir, "#{module}.beam")}
  end

  def unique_module(name),
    do: Module.concat(__MODULE__, "#{name}#{System.unique_integer([:positive])}")

  def complete(project, source, opts \\ []),
    do: project |> env(source, opts) |> SemanticMetadata.complete()

  def hover(project, source, opts \\ []), do: request(:hover, project, source, opts)
  def definition(project, source, opts \\ []), do: request(:definition, project, source, opts)
  def resolve(project, source, opts \\ []), do: request(:resolve, project, source, opts)

  def signature_help(project, source, opts \\ []),
    do: request(:signature_help, project, source, opts)

  def delegated_source(project, source, opts \\ []),
    do: request(:delegated_source, project, source, opts)

  def env(project, source, opts \\ []) do
    {position, document} = CursorSupport.pop_cursor(source, Keyword.put_new(opts, :as, :document))
    {:ok, env} = Env.new(project, Ast.analyze(document), position)
    env
  end

  defp request(function, project, source, opts) do
    env = env(project, source, opts)
    cursor = SemanticMetadata.cursor(project, env.analysis, env.position)
    apply(SemanticMetadata, function, [cursor])
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
  end
end
