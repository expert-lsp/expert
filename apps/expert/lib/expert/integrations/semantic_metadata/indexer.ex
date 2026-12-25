defmodule Expert.Integrations.SemanticMetadata.Indexer do
  @behaviour Expert.Integrations

  alias Expert.Search.Indexer.BeamFile
  alias Expert.Search.Indexer.ETF
  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Search.Indexer.Entry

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

    documents =
      for {document, index} <- Enum.with_index(documents(beam, metadata)),
          entry <- entries(source_path, "#{module}/#{index}", document),
          do: entry

    environments =
      for beam_path when is_binary(beam_path) <- [metadata["beam_path"]],
          {path, env} <- ModuleRegistry.environments(beam_path),
          do:
            Entry.integration(
              source_path,
              @provider,
              :environment,
              path,
              Map.put(env, :module, module)
            )

    documents ++ environments
  end

  def environment_subject_prefix, do: Entry.integration_subject_prefix(@provider, :environment)

  def environment_subject(path),
    do: Entry.integration_subject(@provider, :environment, Forge.Path.normalize(path))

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
    case ETF.decode(attributes, &{:atom, &1}) do
      {:ok, attributes} ->
        for {{:atom, @attribute}, values} <- attributes,
            {{:atom, "elixir_semantic_metadata_v1"}, %{} = document} <- values,
            %{contexts: contexts} = document when is_list(contexts) <- [fields(document)],
            do: document

      :error ->
        []
    end
  end

  defp fields(map) do
    for {{:atom, name}, value} <- map,
        field = @fields[name],
        into: %{},
        do: field(field, value)
  end

  defp field(field, values) when field in [:contexts, :entries] and is_list(values),
    do: {field, for(%{} = value <- values, do: fields(value))}

  defp field(:scopes, %{} = scopes),
    do: {:scopes, for({id, %{} = scope} <- scopes, into: %{}, do: {id, fields(scope)})}

  defp field(:data, data) when is_list(data), do: {:handlers, handlers(data)}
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

  defp lookup(%{mfa: {_module, name, _arity}}) when is_binary(name), do: {:call, name}
  defp lookup(%{language_id: id}) when is_binary(id), do: {:language, id}
  defp lookup(%{sigil: sigil}) when is_binary(sigil), do: {:sigil, sigil}
  defp lookup(_invalid), do: nil

  defp lookup_key({kind, name}), do: "#{kind}/#{name}"
end
