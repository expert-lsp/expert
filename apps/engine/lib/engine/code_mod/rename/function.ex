defmodule Engine.CodeMod.Rename.Function do
  @moduledoc """
  Handles function renaming using the search index for locating all definitions
  and references, and the current document AST for locating the name tokens to edit.
  """
  alias Engine.CodeIntelligence.Entity
  alias Engine.CodeMod.Rename.Conflict
  alias Engine.CodeMod.Rename.Guard
  alias Engine.CodeMod.Rename.Index
  alias Engine.CodeMod.Rename.NameLocator
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Edit
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Formats
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @type target :: %{
          project: Project.t(),
          mfa: {module(), atom(), arity()},
          arities: [arity()],
          definitions: [Entry.t()],
          entries_by_path: %{Path.t() => [Entry.t()]},
          sites: [Guard.site()]
        }

  @spec prepare(Analysis.t(), Position.t()) ::
          {:ok, {:function, target()}, Range.t()}
          | {:error,
             :cannot_rename_function
             | {:unsupported_rename, {module(), atom(), arity()}, Guard.reason()}
             | {:stale_reference, Path.t(), Range.t()}
             | Index.error()}
  def prepare(%Analysis{} = analysis, %Position{} = position) do
    project = Engine.get_project()

    with {:ok, {:call, module, fun_name, arity}, range} <- Entity.resolve(analysis, position),
         false <- is_nil(module),
         {:ok, scope} <- rename_scope(project, module, fun_name, arity),
         {:ok, target} <- load_sites(scope),
         :ok <- Guard.check(target) do
      {:ok, {:function, target}, range}
    else
      {:error, {:unsupported_rename, _, _}} = error -> error
      {:error, {:stale_reference, _, _}} = error -> error
      {:error, :index_not_ready} = error -> error
      {:error, {:search_failed, _}} = error -> error
      _ -> {:error, :cannot_rename_function}
    end
  end

  @spec rename(String.t(), target()) ::
          {:ok, [Document.Changes.t()]}
          | {:error,
             {:name_conflict, {module(), atom(), arity()}, Conflict.reason()}
             | {:stale_reference, Path.t(), Range.t()}
             | {:search_failed, term()}}
  def rename(new_name, %{mfa: {_module, fun_name, _arity}} = target) do
    if Atom.to_string(fun_name) == new_name do
      {:ok, []}
    else
      with :ok <- Conflict.check(target, String.to_atom(new_name)) do
        rename_files(target.entries_by_path, fun_name, new_name)
      end
    end
  end

  defp rename_scope(project, module, fun_name, arity) do
    target_subject = Formats.mfa(module, fun_name, arity)
    function_prefix = Formats.mfa(module, fun_name, "")

    with :ok <- Index.ensure_loaded(project),
         {:ok, entries} <-
           Index.prefix(project, function_prefix, type: {:function, :_}, subtype: :definition) do
      definitions = Enum.filter(entries, &String.starts_with?(&1.subject, function_prefix))

      target_definition_keys =
        definitions
        |> Enum.filter(&(&1.subject == target_subject and owned_entry?(project, &1)))
        |> MapSet.new(&definition_key/1)

      if MapSet.size(target_definition_keys) == 0 do
        :error
      else
        group_definitions =
          Enum.filter(definitions, &MapSet.member?(target_definition_keys, definition_key(&1)))

        build_scope(project, {module, fun_name, arity}, target_subject, group_definitions)
      end
    end
  end

  defp build_scope(project, {module, fun_name, arity}, target_subject, group_definitions) do
    subjects =
      group_definitions
      |> Enum.map(& &1.subject)
      |> then(&[target_subject | &1])
      |> Enum.uniq()

    with {:ok, entries} <- Index.exact_many(project, subjects, type: {:function, :_}) do
      entries_by_path =
        entries
        |> Enum.filter(&owned_entry?(project, &1))
        |> Enum.group_by(& &1.path)

      arities =
        subjects
        |> Enum.map(&subject_arity/1)
        |> Enum.sort()

      {:ok,
       %{
         project: project,
         mfa: {module, fun_name, arity},
         arities: arities,
         definitions: group_definitions,
         entries_by_path: entries_by_path
       }}
    end
  end

  defp load_sites(%{definitions: definitions} = scope) do
    definitions
    |> Enum.group_by(& &1.path)
    |> Enum.sort_by(fn {path, _entries} -> path end)
    |> Enum.reduce_while({:ok, []}, fn {path, entries}, {:ok, sites} ->
      case load_site(path, entries) do
        {:ok, site} -> {:cont, {:ok, [site | sites]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, sites} -> {:ok, Map.put(scope, :sites, Enum.reverse(sites))}
      {:error, _} = error -> error
    end
  end

  defp load_site(path, [%Entry{range: range} | _] = entries) do
    with {:ok, document} <- Document.Store.open_temporary(Document.Path.ensure_uri(path)),
         %Analysis{valid?: true} = analysis <- Ast.analyze(document) do
      {:ok, %{analysis: analysis, entries: entries}}
    else
      _ -> {:error, {:stale_reference, path, range}}
    end
  end

  defp subject_arity(subject) do
    subject
    |> String.split("/")
    |> List.last()
    |> String.to_integer()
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
         version = client_version(document),
         {:ok, locator} <- NameLocator.new(document, fun_name),
         {:ok, locations} <- locate_all(locator, path, entries) do
      edits =
        locations
        |> Enum.map(&to_edit(&1, fun_name, new_name))
        |> Enum.uniq_by(&{range_key(&1.range), &1.text})
        |> Enum.sort_by(&range_key(&1.range), :desc)

      {:ok, Document.Changes.new(document, edits, version)}
    else
      {:error, {:stale_reference, _path, _range}} = error -> error
      _ -> {:error, {:stale_reference, path, first_range}}
    end
  end

  defp client_version(%Document{uri: uri, version: version}) do
    if !Document.Store.temporary?(uri), do: version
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

  defp owned_entry?(%Project{} = project, %Entry{path: path}) do
    Project.owns_path?(project, Document.Path.ensure_path(path))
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
