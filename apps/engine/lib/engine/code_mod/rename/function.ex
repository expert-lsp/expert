defmodule Engine.CodeMod.Rename.Function do
  @moduledoc """
  Handles function renaming using the search index for locating all definitions
  and references, and the current document AST for locating the name tokens to edit.
  """
  alias Engine.CodeIntelligence.Entity
  alias Engine.CodeMod.Rename.NameLocator
  alias Engine.ManagerApi
  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Edit
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Formats
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @spec prepare(Analysis.t(), Position.t()) ::
          {:ok, {:function, {module(), atom(), arity()}}, Range.t()}
          | {:error, :cannot_rename_function}
  def prepare(%Analysis{} = analysis, %Position{} = position) do
    resolve(analysis, position)
  end

  @spec rename(String.t(), {module(), atom(), arity()}) ::
          {:ok, [Document.Changes.t()]}
          | {:error, :cannot_rename_function | {:stale_reference, Path.t(), Range.t()}}
  def rename(new_name, {module, fun_name, arity}) do
    case rename_scope(module, fun_name, arity) do
      {:ok, scope} ->
        rename_files(scope.entries_by_path, fun_name, new_name)

      :error ->
        {:error, :cannot_rename_function}
    end
  end

  defp resolve(%Analysis{} = analysis, %Position{} = position) do
    with {:ok, {:call, module, fun_name, arity}, range} <- Entity.resolve(analysis, position),
         false <- is_nil(module),
         true <- can_rename?(module, fun_name, arity) do
      {:ok, {:function, {module, fun_name, arity}}, range}
    else
      _ ->
        {:error, :cannot_rename_function}
    end
  end

  defp rename_scope(module, fun_name, arity) do
    target_subject = Formats.mfa(module, fun_name, arity)
    function_prefix = Formats.mfa(module, fun_name, "")

    definitions =
      function_prefix
      |> prefix_entries(type: {:function, :_}, subtype: :definition)
      |> Enum.filter(&(function_entry?(&1) and String.starts_with?(&1.subject, function_prefix)))

    target_definition_keys =
      definitions
      |> Enum.filter(&(&1.subject == target_subject and owned_entry?(&1)))
      |> MapSet.new(&definition_key/1)

    if MapSet.size(target_definition_keys) == 0 do
      :error
    else
      subjects =
        definitions
        |> Enum.filter(&MapSet.member?(target_definition_keys, definition_key(&1)))
        |> Enum.map(& &1.subject)
        |> then(&[target_subject | &1])
        |> MapSet.new()

      entries_by_path =
        subjects
        |> Enum.flat_map(&exact_entries(&1, type: {:function, :_}))
        |> Enum.filter(&(function_entry?(&1) and owned_entry?(&1)))
        |> Enum.group_by(& &1.path)

      {:ok, %{entries_by_path: entries_by_path}}
    end
  end

  defp can_rename?(module, fun_name, arity) do
    match?(
      {:ok, %{entries_by_path: map}} when map_size(map) > 0,
      rename_scope(module, fun_name, arity)
    )
  end

  defp rename_files(entries_by_path, fun_name, new_name) do
    entries_by_path
    |> Enum.sort_by(fn {path, _entries} -> path end)
    |> Enum.reduce_while({:ok, []}, fn {path, entries}, {:ok, changes} ->
      case rename_file(path, entries, fun_name, new_name) do
        {:ok, file_changes} -> {:cont, {:ok, [file_changes | changes]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, changes} -> {:ok, Enum.reverse(changes)}
      {:error, _} = error -> error
    end
  end

  defp rename_file(path, entries, fun_name, new_name) do
    entries = Enum.sort_by(entries, &range_key(&1.range))
    [%Entry{range: first_range} | _] = entries
    uri = Document.Path.ensure_uri(path)

    with {:ok, document} <- Document.Store.open_temporary(uri),
         {:ok, locator} <- NameLocator.new(document, fun_name),
         {:ok, locations} <- locate_all(locator, path, entries) do
      edits =
        locations
        |> Enum.map(&to_edit(&1, fun_name, new_name))
        |> Enum.uniq_by(&{range_key(&1.range), &1.text})
        |> Enum.sort_by(&range_key(&1.range), :desc)

      {:ok, Document.Changes.new(document, edits)}
    else
      {:error, {:stale_reference, _path, _range}} = error -> error
      _ -> {:error, {:stale_reference, path, first_range}}
    end
  end

  defp locate_all(locator, path, entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn %Entry{range: range}, {:ok, locations} ->
      case NameLocator.locate(locator, range) do
        {:ok, entry_locations} -> {:cont, {:ok, entry_locations ++ locations}}
        :error -> {:halt, {:error, {:stale_reference, path, range}}}
      end
    end)
  end

  defp to_edit({:name, range}, _fun_name, new_name), do: Edit.new(new_name, range)

  defp to_edit({:insert_as, :new, range}, _fun_name, new_name),
    do: Edit.new(", as: :#{new_name}", range)

  defp to_edit({:insert_as, :old, range}, fun_name, _new_name),
    do: Edit.new(", as: #{inspect(fun_name)}", range)

  defp exact_entries(subject, constraints) do
    case ManagerApi.search_store_exact(Engine.get_project(), subject, constraints) do
      {:ok, entries} ->
        entries

      _ ->
        []
    end
  end

  defp prefix_entries(prefix, constraints) do
    case ManagerApi.search_store_prefix(Engine.get_project(), prefix, constraints) do
      {:ok, entries} -> entries
      _ -> []
    end
  end

  defp function_entry?(%Entry{type: {:function, _}}), do: true
  defp function_entry?(_), do: false

  defp owned_entry?(%Entry{path: path}) do
    case Engine.get_project() do
      %Project{root_uri: uri} = project when not is_nil(uri) ->
        Project.owns_path?(project, Document.Path.ensure_path(path))

      _ ->
        true
    end
  end

  defp definition_key(%Entry{} = entry) do
    {Document.Path.ensure_path(entry.path), range_key(entry.range)}
  end

  defp range_key(%Range{} = range) do
    {
      range.start.line,
      range.start.character,
      range.end.line,
      range.end.character
    }
  end
end
