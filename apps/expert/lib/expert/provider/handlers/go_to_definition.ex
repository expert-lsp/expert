defmodule Expert.Provider.Handlers.GoToDefinition do
  @behaviour Expert.Provider.Handler

  alias Expert.CodeIntelligence.Definition
  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Project.EngineRuntime
  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Location
  alias GenLSP.Requests
  alias GenLSP.Structures

  require Logger

  @impl Expert.Provider.Handler
  def requires_engine?, do: false

  @impl Expert.Provider.Handler
  def handle(
        %Requests.TextDocumentDefinition{params: %Structures.DefinitionParams{} = params},
        %Context{} = context
      ) do
    %Context{document: document, project: project} = context

    result =
      with :ignore <- semantic_definition(project, document, params.position),
           {:ok, nil} <- Definition.definition(project, document, params.position) do
        fallback_to_engine(project, document, params.position)
      end

    case result do
      {:ok, _native_location} = result ->
        result

      {:error, reason} ->
        Logger.error("GoToDefinition failed: #{inspect(reason)}")
        {:ok, nil}
    end
  end

  defp fallback_to_engine(project, document, position) do
    if EngineRuntime.available?(project) do
      EngineApi.definition(project, document, position)
    else
      {:ok, nil}
    end
  end

  defp semantic_definition(project, document, position) do
    with true <- EngineRuntime.available?(project),
         {:ok, _document, %Analysis{} = analysis} <- Document.Store.fetch(document.uri, :analysis),
         cursor = SemanticMetadata.cursor(project, analysis, position),
         [] <- SemanticMetadata.definition(cursor) do
      resolved_definition(project, analysis, position, cursor)
    else
      [_ | _] = locations -> {:ok, locations}
      _ -> :ignore
    end
  end

  defp resolved_definition(project, analysis, position, cursor) do
    case SemanticMetadata.resolve(cursor) do
      {:entity, entity, _range} ->
        EngineApi.entity_definition(project, analysis.document, entity)

      {:delegate, source} ->
        {delegated, delegated_position} = Positions.delegated(analysis, source, position)

        with {:ok, locations} <- EngineApi.definition(project, delegated, delegated_position),
             do: {:ok, to_document(locations, delegated.document, analysis.document)}

      :ignore ->
        :ignore
    end
  end

  defp to_document(locations, delegated, document) when is_list(locations),
    do: Enum.map(locations, &to_document(&1, delegated, document))

  defp to_document(%Location{uri: uri} = location, delegated, %Document{uri: uri} = document),
    do: Location.new(Positions.from_delegated(location.range, delegated, document), document)

  defp to_document(location, _delegated, _document), do: location
end
