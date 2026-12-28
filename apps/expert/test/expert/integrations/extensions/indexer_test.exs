defmodule Expert.Integrations.Extensions.IndexerTest do
  use Expert.Test.SemanticMetadataCase, async: false

  alias Expert.Integrations.Extensions.Indexer
  alias Expert.Search.Indexer.BeamFile
  alias Expert.Search.Store

  setup do
    compiler_options = Code.compiler_options()
    Code.compiler_options(debug_info: true)
    on_exit(fn -> Code.compiler_options(compiler_options) end)
  end

  test "merges the handlers of each facet of an application", %{project: project} do
    elixir = [%{handler: {Lint.Elixir, :saved, 1}, documents: [%{language_id: "elixir"}]}]
    heex = [%{handler: {Lint.Heex, :saved, 1}, documents: [%{language_id: "heex"}]}]

    index(project, :lint, %{
      facets: %{initialize: [{Lint.Elixir, :initialize, 1}], did_save: elixir}
    })

    index(project, :lint, %{facets: %{did_save: heex}})
    index(project, :format, %{facets: %{did_open: elixir}})

    elixir = %{
      "handler" => {"Elixir.Lint.Elixir", "saved", 1},
      "documents" => [%{"language_id" => "elixir"}]
    }

    heex = %{
      "handler" => {"Elixir.Lint.Heex", "saved", 1},
      "documents" => [%{"language_id" => "heex"}]
    }

    assert %{"lint" => lint, "format" => format} = Indexer.facets_by_app(project)
    assert format == %{"did_open" => [elixir]}
    assert lint["initialize"] == [{"Elixir.Lint.Elixir", "initialize", 1}]
    assert Enum.sort(lint["did_save"]) == Enum.sort([elixir, heex])
  end

  test "skips invalid manifests", %{project: project} do
    index(project, :lint, :invalid)
    index(project, :lint, %{facets: :invalid})
    index(project, :lint, %{facets: %{did_save: :invalid}})

    assert Indexer.facets_by_app(project) == %{}
  end

  @tag :tmp_dir
  test "reads a manifest without creating its atoms", %{project: project, tmp_dir: tmp_dir} do
    suffix = System.unique_integer([:positive])
    module = "Expert.Integrations.Extensions.IndexerTest.AtomFree#{suffix}"
    function = "never_seen_before_#{suffix}"
    source_path = Path.join(tmp_dir, "atom_free.ex")

    File.write!(source_path, """
    defmodule #{module} do
      Module.register_attribute(__MODULE__, :expert_extension, accumulate: true, persist: true)
      @expert_extension {:expert_extension_v1, %{facets: %{shutdown: [{__MODULE__, :#{function}, 1}]}}}
    end
    """)

    elixirc = System.find_executable("elixirc") || raise "could not find elixirc"
    {_output, 0} = System.cmd(elixirc, ["-o", tmp_dir, source_path], stderr_to_stdout: true)
    beam = File.read!(Path.join(tmp_dir, "Elixir.#{module}.beam"))
    {:ok, _module, exports, {:ok, metadata}} = BeamFile.read(beam)

    assert [entry] = Indexer.index(project, beam, exports, metadata, source_path)
    assert entry.metadata.payload == %{"shutdown" => [{"Elixir.#{module}", function, 1}]}
    assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> module) end
    assert_raise ArgumentError, fn -> String.to_existing_atom(function) end
  end

  defp index(project, application, manifest) do
    module = unique_module("Manifest")

    [{^module, beam}] =
      Code.compile_string("""
      defmodule #{inspect(module)} do
        Module.register_attribute(__MODULE__, :expert_extension, accumulate: true, persist: true)
        @expert_extension #{inspect({:expert_extension_v1, manifest})}
      end
      """)

    {:ok, _module, exports, {:ok, metadata}} = BeamFile.read(beam)
    entries = Indexer.index(project, beam, exports, metadata, file_path(project, "lib/lint.ex"))
    Store.insert(project, Enum.map(entries, &%{&1 | application: application}))
  end
end
