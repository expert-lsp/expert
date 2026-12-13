defmodule Expert.Integrations.SemanticMetadata.Entity do
  @moduledoc false

  alias Expert.CodeIntelligence.References
  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Ast.Analysis
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Project

  def resolve(%Project{} = project, %Analysis{} = analysis, %Position{} = position, cursor) do
    case SemanticMetadata.resolve(cursor) do
      {:entity, entity, range} ->
        {:ok, entity, range || Range.new(position, position)}

      {:delegate, source} ->
        {delegated, delegated_position} = Positions.delegated(analysis, source, position)

        with {:ok, entity, range} <-
               EngineApi.resolve_entity(project, delegated, delegated_position),
             do:
               {:ok, entity,
                Positions.from_delegated(range, delegated.document, analysis.document)}

      :ignore ->
        with :error <- References.indexed_call(project, analysis, position),
             do: EngineApi.resolve_entity(project, analysis, position)
    end
  end

  def to_spec(_project, {kind, module}) when kind in [:module, :struct],
    do: %{kind: kind, module: module}

  def to_spec(project, {:call, module, name, arity}) do
    kind =
      case ModuleRegistry.module_exports(project, module) do
        {:ok, %{macros: macros}} ->
          if {Atom.to_string(name), arity} in macros, do: :macro, else: :function

        :error ->
          :function
      end

    %{kind: kind, module: module, name: name, arity: arity}
  end

  def to_spec(_project, {:type, module, name, arity}),
    do: %{kind: :type, module: module, name: name, arity: arity}

  def to_spec(_project, _entity), do: nil
end
