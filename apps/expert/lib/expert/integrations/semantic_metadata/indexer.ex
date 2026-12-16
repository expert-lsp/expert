defmodule Expert.Integrations.SemanticMetadata.Indexer do
  @behaviour Expert.Integrations

  alias Expert.Search.Indexer.BeamFile
  alias Expert.Search.Indexer.ETF
  alias Forge.Search.Indexer.Entry

  require Logger

  @provider "semantic"
  @attribute "elixir_semantic_metadata"
  @fields Map.new(
            ~w(argument block contexts data doc entries kind language_id mfa name scope scopes
               sigil value value_scope)a,
            &{Atom.to_string(&1), &1}
          )

  @impl Expert.Integrations
  def index(_project, beam, _exports, metadata, source_path) do
    module = Map.fetch!(metadata, "module")

    for {document, index} <- Enum.with_index(documents(beam, metadata)),
        entry <- entries(source_path, "#{module}/#{index}", document),
        do: entry
  rescue
    exception ->
      Logger.warning(
        "Could not index the semantic metadata of #{metadata["module"]}\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      []
  end

  def entries(source_path, key, document) do
    lookups =
      for lookup <- Enum.uniq(handler_lookups(document) ++ Enum.map(document.contexts, &lookup/1)),
          do: Entry.integration(source_path, @provider, :context, lookup_key(lookup), key)

    [Entry.integration(source_path, @provider, :dsl, key, document) | lookups]
  end

  def document_subject(key), do: Entry.integration_subject(@provider, :dsl, key)

  def lookup_subject_prefix, do: Entry.integration_subject_prefix(@provider, :context)

  def lookup_subject(lookup),
    do: Entry.integration_subject(@provider, :context, lookup_key(lookup))

  defp documents(beam, metadata) do
    with true <- List.keymember?(Map.get(metadata, "attributes", []), @attribute, 0),
         {:ok, attributes} <- BeamFile.chunk(beam, "Attr") do
      decode(attributes)
    else
      _ -> []
    end
  end

  @doc """
  Decodes the documents in the attributes of a module without creating atoms.

  For example, the context

      %{mfa: {My.Query, :from, 2}, argument: 1, scope: :options}

  becomes

      %{mfa: {"Elixir.My.Query", "from", 2}, argument: 1, scope: {:atom, "options"}}

  Names are strings. Scope names and literal values can be atoms or strings, so
  their atoms are `{:atom, name}`.
  """
  def decode(attributes) do
    {:ok, attributes} = ETF.decode(attributes, &{:atom, &1})

    for {{:atom, @attribute}, values} <- attributes,
        {{:atom, "elixir_semantic_metadata_v1"}, document} <- values,
        do: fields(document)
  end

  defp fields(map) do
    for {{:atom, name}, value} <- map,
        field = @fields[name],
        into: %{},
        do: field(field, value)
  end

  defp field(field, values) when field in [:contexts, :entries],
    do: {field, Enum.map(values, &fields/1)}

  defp field(:scopes, scopes),
    do: {:scopes, Map.new(scopes, fn {id, scope} -> {id, fields(scope)} end)}

  defp field(:data, data), do: {:handlers, handlers(data)}
  defp field(:mfa, {{:atom, module}, {:atom, name}, arity}), do: {:mfa, {module, name, arity}}

  defp field(:doc, {{:atom, module}, {:atom, kind}, {:atom, name}, arity}),
    do: {:doc, {module, kind, name, arity}}

  defp field(field, {:atom, name}) when field in [:block, :kind, :name], do: {field, name}
  defp field(field, value), do: {field, value}

  defp handlers(data) do
    for {{:atom, "expert"}, %{{:atom, "facets"} => %{} = facets}} <- data,
        {{:atom, facet}, handlers} when is_list(handlers) <- facets,
        {{:atom, module}, {:atom, function}, 1} <- handlers,
        do: {facet, {module, function}}
  end

  defp handler_lookups(document) do
    if List.keymember?(Map.get(document, :handlers, []), "references", 0),
      do: [{:handlers, :references}],
      else: []
  end

  defp lookup(%{mfa: {_module, name, _arity}}), do: {:call, name}
  defp lookup(%{language_id: language_id}), do: {:language, language_id}
  defp lookup(%{sigil: sigil}), do: {:sigil, sigil}

  defp lookup_key({kind, name}), do: "#{kind}/#{name}"
end
