defmodule Expert.Integrations.SemanticMetadata.Indexer do
  @behaviour Expert.Integrations

  alias Expert.Integrations.SemanticMetadata.Handlers
  alias Expert.Search.Indexer.BeamFile
  alias Forge.Search.Indexer.Entry

  @provider "semantic"
  @attribute "elixir_semantic_metadata"

  @impl Expert.Integrations
  def index(_project, beam, _exports, metadata, source_path) do
    module = Map.fetch!(metadata, "module")

    for {document, index} <- Enum.with_index(documents(beam, metadata)),
        entry <- entries(source_path, "#{module}/#{index}", document),
        do: entry
  end

  def entries(source_path, key, document) do
    lookups =
      for lookup when lookup != nil <-
            Enum.uniq(handler_lookups(document) ++ Enum.map(document.contexts, &lookup/1)),
          do: Entry.integration(source_path, @provider, :context, lookup_key(lookup), key)

    [Entry.integration(source_path, @provider, :dsl, key, document) | lookups]
  end

  def document_subject(key), do: Entry.integration_subject(@provider, :dsl, key)

  def lookup_subject_prefix, do: Entry.integration_subject_prefix(@provider, :context)

  def lookup_subject(lookup),
    do: Entry.integration_subject(@provider, :context, lookup_key(lookup))

  # Decoding the attributes creates an atom for every name in them, so we only
  # decode the modules that publish semantic metadata.
  defp documents(beam, metadata) do
    with true <- List.keymember?(Map.get(metadata, "attributes", []), @attribute, 0),
         {:ok, chunk} <- BeamFile.chunk(beam, "Attr") do
      for {:elixir_semantic_metadata, values} <- :erlang.binary_to_term(chunk),
          {:elixir_semantic_metadata_v1, %{contexts: contexts} = document}
          when is_list(contexts) <- List.wrap(values),
          do: document
    else
      _ -> []
    end
  end

  defp handler_lookups(document) do
    case Handlers.document_handlers(document, :references) do
      [] -> []
      _handlers -> [{:handlers, :references}]
    end
  end

  defp lookup(%{mfa: {_module, name, _arity}}) when is_atom(name), do: {:call, name}
  defp lookup(%{language_id: id}) when is_binary(id), do: {:language, id}
  defp lookup(%{sigil: sigil}) when is_binary(sigil), do: {:sigil, sigil}
  defp lookup(_invalid), do: nil

  defp lookup_key({kind, name}), do: "#{kind}/#{name}"
end
