defmodule Expert.Integrations.SemanticMetadata.IndexerTest do
  use ExUnit.Case, async: false

  import Forge.Test.Fixtures

  alias Expert.Integrations.SemanticMetadata.Indexer
  alias Expert.Search.Indexer.BeamFile
  alias Expert.Test.SemanticMetadataCase
  alias Forge.Search.Indexer.Entry

  test "stores each document of a module in its own entry" do
    first = document(:first)
    second = document(:second)

    binary = compile_metadata!([first, second])
    {:ok, _module, exports, {:ok, metadata}} = BeamFile.read(binary)
    entries = Indexer.index(project(), binary, exports, metadata, file_path(project(), "lib.ex"))

    assert [
             %Entry{type: :metadata, subtype: :integration, subject: first_subject} = first_entry,
             %Entry{subject: second_subject} = second_entry
           ] = Enum.filter(entries, &is_map(&1.metadata.payload))

    assert first_entry.metadata.payload == first
    assert second_entry.metadata.payload == second
    assert first_subject != second_subject
  end

  test "skips a module with invalid metadata" do
    binary = compile_metadata!([%{contexts: :invalid}])
    {:ok, _module, exports, {:ok, metadata}} = BeamFile.read(binary)

    assert [] =
             Indexer.index(project(), binary, exports, metadata, file_path(project(), "lib.ex"))
  end

  test "points a lookup entry to the document for each call, language and sigil" do
    document = %{
      contexts: [
        %{mfa: {My.Query, :from, 1}, argument: 0, scope: :sources},
        %{mfa: {My.Query, :from, 2}, argument: 1, scope: :sources},
        %{language_id: "eex", scope: :sources},
        %{sigil: "H", scope: :sources}
      ],
      scopes: %{sources: %{entries: []}}
    }

    [document_entry | lookups] =
      Indexer.entries(file_path(project(), "lib.ex"), "My.Query/0", document)

    assert document_entry.subject == Indexer.document_subject("My.Query/0")
    assert Enum.all?(lookups, &(&1.metadata.payload == "My.Query/0"))

    assert Enum.map(lookups, & &1.subject) == [
             Indexer.lookup_subject({:call, :from}),
             Indexer.lookup_subject({:language, "eex"}),
             Indexer.lookup_subject({:sigil, "H"})
           ]
  end

  defp document(scope) do
    %{
      contexts: [%{mfa: {My.DSL, :configure, 1}, block: :do, scope: scope}],
      scopes: %{scope => %{entries: []}}
    }
  end

  defp compile_metadata!(documents) do
    module = SemanticMetadataCase.unique_module("Metadata")

    attributes =
      Enum.map_join(documents, "\n", fn document ->
        "@elixir_semantic_metadata #{inspect({:elixir_semantic_metadata_v1, document}, limit: :infinity)}"
      end)

    options = Code.compiler_options()
    Code.compiler_options(debug_info: true)

    try do
      [{^module, binary}] =
        Code.compile_string("""
        defmodule #{inspect(module)} do
          Module.register_attribute(__MODULE__, :elixir_semantic_metadata,
            accumulate: true,
            persist: true
          )

          #{attributes}
        end
        """)

      :code.purge(module)
      :code.delete(module)
      binary
    after
      Code.compiler_options(options)
    end
  end
end
