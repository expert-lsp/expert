defmodule Expert.CodeIntelligence.References do
  @moduledoc "Finds references with manager-owned index data and Engine entity resolution."

  alias Expert.CodeIntelligence.Variable
  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Search.Indexer
  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.Manifest
  alias Expert.Search.Indexer.ManifestStore
  alias Expert.Search.Store
  alias Expert.Search.Subject
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Location
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  def references(
        %Project{} = project,
        %Analysis{} = analysis,
        %Position{} = position,
        include_definitions?,
        engine_ready? \\ true
      ) do
    case variable_at(analysis, position) do
      {:ok, name} ->
        analysis
        |> Variable.references(position, name, include_definitions?)
        |> Enum.map(&Location.new(&1.range, analysis.document.uri))

      :error when engine_ready? ->
        with :ignore <- integration_references(project, analysis, position, include_definitions?),
             entry = entry_at(project, analysis, position),
             [] <-
               entry
               |> references_for_entry(project, include_definitions?)
               |> add_provided(project, entry_entity(entry)) do
          engine_references(project, analysis, position, include_definitions?)
        end

      :error ->
        project
        |> entry_at(analysis, position)
        |> references_for_entry(project, include_definitions?)
    end
  end

  defp integration_references(project, analysis, position, include_definitions?) do
    cursor = SemanticMetadata.cursor(project, analysis, position)

    case SemanticMetadata.resolve(cursor) do
      {:entity, entity, range} ->
        find_references({:ok, entity, range}, project, analysis, position, include_definitions?)

      {:delegate, source} ->
        {delegated, position} = Positions.delegated(analysis, source, position)
        engine_references(project, delegated, position, include_definitions?)

      :ignore ->
        :ignore
    end
  end

  def indexed_call(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    with true <- current_document?(project, analysis.document),
         {:ok, references} <-
           Store.all(project, paths: [analysis.document.path], subtype: :reference),
         %Entry{type: {kind, _}, subject: subject, range: range} when kind in [:function, :macro] <-
           containing_entry(references, analysis, position, :reference),
         {module, function, arity} <- Forge.Code.parse_mfa(subject) do
      {:ok, {:call, module, function, arity}, range}
    else
      _ -> :error
    end
  end

  defp engine_references(project, analysis, position, include_definitions?) do
    project
    |> EngineApi.resolve_entity(analysis, position)
    |> find_references(project, analysis, position, include_definitions?)
  end

  defp entry_entity(%Entry{type: {kind, _}, subject: subject}) when kind in [:function, :macro] do
    case Forge.Code.parse_mfa(subject) do
      {module, function, arity} -> {:call, module, function, arity}
      nil -> nil
    end
  end

  defp entry_entity(%Entry{type: type, subject: subject}) when type in [:module, :struct],
    do: {type, subject}

  defp entry_entity(_entry), do: nil

  defp add_provided(references, _project, nil), do: references

  defp add_provided(references, project, entity) do
    Enum.uniq_by(references ++ SemanticMetadata.references(project, entity), fn
      %Location{range: range} = location ->
        {Location.uri(location), range.start.line, range.start.character, range.end.line,
         range.end.character}
    end)
  end

  def entry_at(
        %Project{} = project,
        %Analysis{} = analysis,
        %Position{} = position,
        subtype \\ :_
      ) do
    {:ok, entries} = Indexer.Quoted.entries_at(analysis, project, position)
    containing_entry(entries, analysis, position, subtype)
  end

  defp containing_entry(entries, %Analysis{} = analysis, %Position{} = position, subtype) do
    function = function_at(analysis, position)

    entries
    |> Enum.filter(fn
      %Entry{subtype: entry_subtype} when subtype != :_ and entry_subtype != subtype ->
        false

      %Entry{type: {kind, _}, subject: subject, range: %Range{} = range}
      when kind in [:function, :macro] ->
        Range.contains?(range, position) and
          match?({_module, ^function, _arity}, Forge.Code.parse_mfa(subject))

      %Entry{range: %Range{} = range} ->
        Range.contains?(range, position)

      _ ->
        false
    end)
    |> Enum.min_by(&{entry_rank(&1), range_size(&1)}, fn -> nil end)
  end

  defp entry_rank(%Entry{type: :struct}), do: 0
  defp entry_rank(%Entry{}), do: 1

  defp range_size(%Entry{range: range}) do
    {range.end.line - range.start.line, range.end.character - range.start.character}
  end

  defp function_at(%Analysis{} = analysis, %Position{} = position) do
    case Ast.surround_context(analysis, position) do
      {:ok, %{context: {:dot, _, function}}} -> List.to_atom(function)
      {:ok, %{context: {:local_call, function}}} -> List.to_atom(function)
      {:ok, %{context: {:local_arity, function}}} -> List.to_atom(function)
      {:ok, %{context: {:local_or_var, function}}} -> local_function(analysis, position, function)
      _ -> nil
    end
  end

  defp local_function(analysis, position, function) do
    function = List.to_atom(function)

    case Variable.definition(analysis, position, function) do
      {:ok, %Entry{}} -> nil
      :error -> function
    end
  end

  defp references_for_entry(
         %Entry{type: {kind, _}, subject: subject},
         %Project{} = project,
         include_definitions?
       )
       when kind in [:function, :macro] do
    case Forge.Code.parse_mfa(subject) do
      {module, function, _arity} ->
        do_find_references({:call, module, function, 0}, project, include_definitions?)

      nil ->
        []
    end
  end

  defp references_for_entry(
         %Entry{subject: subject, type: type},
         %Project{} = project,
         include_definitions?
       ) do
    query(subject, project, type: type, subtype: subtype(include_definitions?))
  end

  defp references_for_entry(nil, %Project{}, _include_definitions?), do: []

  defp find_references(
         {:ok, resolved, _range},
         %Project{} = project,
         %Analysis{} = analysis,
         %Position{} = position,
         include_definitions?
       ) do
    resolved = maybe_rewrite_resolution(resolved, analysis, position)

    resolved
    |> do_find_references(project, include_definitions?)
    |> add_provided(project, resolved)
  end

  defp find_references(_result, _project, _analysis, _position, _include_definitions?), do: []

  defp do_find_references({:module, module}, %Project{} = project, include_definitions?) do
    module
    |> Subject.module()
    |> query(project, type: :module, subtype: subtype(include_definitions?))
  end

  defp do_find_references({:struct, module}, %Project{} = project, include_definitions?) do
    module
    |> Subject.module()
    |> query(project, type: :struct, subtype: subtype(include_definitions?))
  end

  defp do_find_references(
         {:call, module, function_name, _arity},
         %Project{} = project,
         include_definitions?
       ) do
    subject = Subject.mfa(module, function_name, "")
    subtype = subtype(include_definitions?)

    case Store.prefix(project, subject, type: :_, subtype: subtype) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&function_entry?/1)
        |> Enum.map(&to_location/1)

      _ ->
        []
    end
  end

  defp do_find_references(
         {:module_attribute, module, attribute_name},
         %Project{} = project,
         include_definitions?
       ) do
    module
    |> Subject.module_attribute(attribute_name)
    |> query(project, type: :module_attribute, subtype: subtype(include_definitions?))
  end

  defp do_find_references(_resolved, _project, _include_definitions?), do: []

  defp function_entry?(%Entry{type: {:function, type}}) when type not in [:spec, :import],
    do: true

  defp function_entry?(_), do: false

  defp maybe_rewrite_resolution({:call, Kernel, :defstruct, 1}, analysis, position) do
    case Analyzer.current_module(analysis, position) do
      {:ok, struct_module} -> {:struct, struct_module}
      _ -> {:call, Kernel, :defstruct, 1}
    end
  end

  defp maybe_rewrite_resolution(resolution, _analysis, _position), do: resolution

  defp to_location(%Entry{} = entry) do
    entry.path
    |> Document.Path.ensure_uri()
    |> then(&Location.new(entry.range, &1))
  end

  defp query(subject, %Project{} = project, opts) do
    case Store.exact(project, subject, opts) do
      {:ok, entries} -> Enum.map(entries, &to_location/1)
      _ -> []
    end
  end

  defp subtype(true = _include_definitions?), do: :_
  defp subtype(false = _include_definitions?), do: :reference

  defp variable_at(%Analysis{} = analysis, %Position{} = position) do
    case Ast.surround_context(analysis, position) do
      {:ok, %{context: {:local_or_var, name}}} ->
        name = List.to_atom(name)

        case Variable.definition(analysis, position, name) do
          {:ok, _definition} -> {:ok, name}
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp current_document?(_project, %Document{dirty?: true}), do: false

  defp current_document?(project, %Document{} = document) do
    with {:ok, manifest} <- ManifestStore.load(project),
         {:ok, entry} <- Manifest.fetch(manifest, document.path),
         true <- Manifest.Entry.matches_file?(entry) do
      File.read(document.path) == {:ok, Document.to_string(document)}
    else
      _ -> false
    end
  end
end
