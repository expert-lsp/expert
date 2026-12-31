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
  alias Forge.Result
  alias Forge.Search.Indexer.Entry

  @type target :: %{
          project: Project.t(),
          mfa: {module(), atom(), arity()},
          arities: [arity()],
          definitions: [Entry.t()],
          sites: [Guard.site()]
        }

  @spec prepare(Analysis.t(), Position.t()) ::
          {:ok, {:function, target()}, Range.t()}
          | {:error,
             :not_renamable
             | {:unsupported_rename, {module(), atom(), arity()}, Guard.reason()}
             | {:stale_reference, Path.t(), Range.t()}
             | Index.error()}
  def prepare(%Analysis{} = analysis, %Position{} = position) do
    project = Engine.get_project()

    with {:ok, {:call, module, fun_name, arity}, range} <- resolve_call(analysis, position),
         {:ok, group} <- definition_group(project, module, fun_name, arity),
         {:ok, target} <- load_sites(group),
         :ok <- Guard.check(target) do
      {:ok, {:function, target}, range}
    end
  end

  defp resolve_call(analysis, position) do
    case Entity.resolve(analysis, position) do
      {:ok, {:call, module, _fun_name, _arity}, _range} = resolved when not is_nil(module) ->
        resolved

      _ ->
        {:error, :not_renamable}
    end
  end

  @spec rename(String.t(), target()) ::
          {:ok, [Document.Changes.t()]}
          | {:error,
             {:name_conflict, {module(), atom(), arity()}, Conflict.reason()}
             | {:stale_reference, Path.t(), Range.t()}
             | Index.error()}
  def rename(new_name, %{mfa: {_module, fun_name, _arity}} = target) do
    if Atom.to_string(fun_name) == new_name do
      {:ok, []}
    else
      with :ok <- Conflict.check(target, String.to_atom(new_name)),
           {:ok, entries_by_path} <- load_references(target) do
        analyses =
          Map.new(target.sites, fn %{analysis: analysis, entries: [entry | _]} ->
            {entry.path, analysis}
          end)

        rename_files(entries_by_path, analyses, fun_name, new_name)
      end
    end
  end

  defp definition_group(project, module, fun_name, arity) do
    target_subject = Formats.mfa(module, fun_name, arity)
    function_prefix = Formats.mfa(module, fun_name, "")

    with {:ok, entries} <- Index.prefix(project, function_prefix, subtype: :definition) do
      definitions =
        Enum.filter(entries, fn entry ->
          Index.function_entry?(entry) and String.starts_with?(entry.subject, function_prefix)
        end)

      target_definition_keys =
        definitions
        |> Enum.filter(&(&1.subject == target_subject and owned_entry?(project, &1)))
        |> MapSet.new(&definition_key/1)

      if MapSet.size(target_definition_keys) == 0 do
        {:error, :not_renamable}
      else
        group_definitions =
          Enum.filter(definitions, &MapSet.member?(target_definition_keys, definition_key(&1)))

        arities =
          group_definitions
          |> Enum.map(&subject_arity(&1.subject))
          |> Enum.uniq()
          |> Enum.sort()

        {:ok,
         %{
           project: project,
           mfa: {module, fun_name, arity},
           arities: arities,
           definitions: group_definitions
         }}
      end
    end
  end

  defp load_references(%{project: project, definitions: definitions}) do
    subjects = definitions |> Enum.map(& &1.subject) |> Enum.uniq()

    with {:ok, entries} <- Index.exact_many(project, subjects, []) do
      {:ok,
       entries
       |> Enum.filter(&(Index.function_entry?(&1) and owned_entry?(project, &1)))
       |> Enum.group_by(& &1.path)}
    end
  end

  defp load_sites(%{definitions: definitions} = group) do
    definitions
    |> Enum.group_by(& &1.path)
    |> Enum.sort_by(fn {path, _entries} -> path end)
    |> Result.map_ok(fn {path, entries} -> load_site(path, entries) end)
    |> case do
      {:ok, sites} -> {:ok, Map.put(group, :sites, sites)}
      {:error, _} = error -> error
    end
  end

  defp load_site(path, [%Entry{range: range} | _] = entries) do
    case load_analysis(path) do
      {:ok, analysis} -> {:ok, %{analysis: analysis, entries: entries}}
      :error -> {:error, {:stale_reference, path, range}}
    end
  end

  defp load_analysis(analyses, path) do
    case Map.fetch(analyses, path) do
      {:ok, analysis} -> {:ok, analysis}
      :error -> load_analysis(path)
    end
  end

  @spec load_analysis(Path.t()) :: {:ok, Analysis.t()} | :error
  def load_analysis(path) do
    with {:ok, document} <- Document.Store.open_temporary(Document.Path.ensure_uri(path)),
         %Analysis{valid?: true} = analysis <- Ast.analyze(document) do
      {:ok, analysis}
    else
      _ -> :error
    end
  end

  defp subject_arity(subject) do
    subject
    |> String.split("/")
    |> List.last()
    |> String.to_integer()
  end

  defp rename_files(entries_by_path, analyses, fun_name, new_name) do
    entries_by_path
    |> Enum.sort_by(fn {path, _entries} -> path end)
    |> Result.map_ok(fn {path, entries} ->
      rename_file(path, entries, analyses, fun_name, new_name)
    end)
  end

  defp rename_file(path, entries, analyses, fun_name, new_name) do
    entries = Enum.sort_by(entries, &range_key(&1.range))
    [%Entry{range: first_range} | _] = entries

    with {:ok, analysis} <- load_analysis(analyses, path),
         document = analysis.document,
         version = client_version(document),
         {:ok, locator} <- NameLocator.new(analysis, fun_name),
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

  @spec client_version(Document.t()) :: Document.version() | nil
  def client_version(%Document{uri: uri, version: version}) do
    if !Document.Store.temporary?(uri), do: version
  end

  defp locate_all(locator, path, entries) do
    with {:ok, locations} <-
           Result.map_ok(entries, fn %Entry{range: range} ->
             case NameLocator.locate(locator, range) do
               {:ok, entry_locations} -> {:ok, entry_locations}
               :error -> {:error, {:stale_reference, path, range}}
             end
           end) do
      {:ok, Enum.concat(locations)}
    end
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
