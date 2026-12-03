defmodule Engine.CodeMod.Rename.Conflict do
  @moduledoc """
  Detects when renaming a function to a new name would clash with an existing
  function of the same arity.

  A clash happens when the module already defines the new name, or when the new
  name is imported into the module at the definition site (including the
  functions and macros of `Kernel`).
  """
  alias Engine.Analyzer
  alias Engine.Analyzer.Aliases
  alias Engine.CodeMod.Rename.Index
  alias Engine.Module.Loader
  alias Forge.Ast.Analysis
  alias Forge.Ast.Analysis.Import
  alias Forge.Ast.Analysis.Scope
  alias Forge.Document.Position
  alias Forge.Formats
  alias Forge.Search.Indexer.Entry

  @type reason :: :already_defined | {:imported, module()}

  @spec check(map(), atom()) ::
          :ok
          | {:error,
             {:name_conflict, {module(), atom(), arity()}, reason()}
             | {:search_failed, term()}}
  def check(%{mfa: {module, _, _}, arities: arities, sites: sites, project: project}, new_name)
      when is_atom(new_name) do
    case first_hit(arities, &arity_conflict(project, module, new_name, &1, sites)) do
      {:ok, nil} -> :ok
      {:ok, {arity, reason}} -> {:error, {:name_conflict, {module, new_name, arity}, reason}}
      {:error, _} = error -> error
    end
  end

  defp arity_conflict(project, module, new_name, arity, sites) do
    with {:ok, defined?} <- defined?(project, module, new_name, arity),
         {:ok, reason} <- conflict_reason(project, defined?, sites, new_name, arity) do
      {:ok, reason && {arity, reason}}
    end
  end

  defp conflict_reason(_project, true, _sites, _new_name, _arity), do: {:ok, :already_defined}

  defp conflict_reason(project, false, sites, new_name, arity) do
    with {:ok, imported} <- imported_from(project, sites, new_name, arity) do
      {:ok, imported && {:imported, imported}}
    end
  end

  defp defined?(project, module, new_name, arity) do
    subject = Formats.mfa(module, new_name, arity)

    Enum.reduce_while([{:function, :_}, {:macro, :_}], {:ok, false}, fn type, acc ->
      case Index.exact(project, subject, type: type, subtype: :definition) do
        {:ok, []} -> {:cont, acc}
        {:ok, [_ | _]} -> {:halt, {:ok, true}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp imported_from(project, sites, new_name, arity) do
    first_hit(sites, fn %{analysis: analysis, entries: entries} ->
      position = definition_position(entries)

      case loaded_import(analysis, position, new_name, arity) do
        nil -> unloaded_import(project, analysis, position, new_name, arity)
        imported_module -> {:ok, imported_module}
      end
    end)
  end

  defp first_hit(enumerable, fun) do
    Enum.reduce_while(enumerable, {:ok, nil}, fn item, acc ->
      case fun.(item) do
        {:ok, nil} -> {:cont, acc}
        other -> {:halt, other}
      end
    end)
  end

  defp definition_position(entries) do
    entries
    |> Enum.map(& &1.range.start)
    |> Enum.min_by(&{&1.line, &1.character})
  end

  defp loaded_import(analysis, position, new_name, arity) do
    analysis
    |> Analyzer.imports_at(position)
    |> Enum.find_value(fn
      {imported_module, ^new_name, ^arity} -> imported_module
      _ -> nil
    end)
  end

  defp unloaded_import(project, analysis, position, new_name, arity) do
    case Analysis.scopes_at(analysis, position) do
      [%Scope{} = scope | _] ->
        scope.imports
        |> Enum.filter(&(Position.compare(&1.range.start, position) == :lt))
        |> first_hit(&exported_by_unloaded_import(project, &1, scope, new_name, arity))

      _ ->
        {:ok, nil}
    end
  end

  defp exported_by_unloaded_import(project, %Import{} = import, scope, new_name, arity) do
    imported_module = Aliases.resolve_at(scope, import.module, import.range.start.line)

    with false <- Loader.ensure_loaded?(imported_module),
         kinds when kinds != [] <- imported_kinds(import.selector, new_name, arity),
         {:ok, exports?} <- exports?(project, imported_module, kinds, new_name, arity) do
      {:ok, if(exports?, do: imported_module)}
    else
      {:error, _} = error -> error
      _ -> {:ok, nil}
    end
  end

  defp imported_kinds(:all, _name, _arity), do: [:function, :macro]
  defp imported_kinds([only: :functions], _name, _arity), do: [:function]
  defp imported_kinds([only: :macros], _name, _arity), do: [:macro]
  defp imported_kinds([only: :sigils], _name, _arity), do: []
  defp imported_kinds([only: pairs], _name, _arity) when is_list(pairs), do: []

  defp imported_kinds([except: excluded], name, arity) when is_list(excluded) do
    if {name, arity} in excluded, do: [], else: [:function, :macro]
  end

  defp exports?(project, imported_module, kinds, name, arity) do
    subject = Formats.mfa(imported_module, name, arity)

    with {:ok, entries} <- Index.exact(project, subject, subtype: :definition) do
      {:ok,
       Enum.any?(entries, fn
         %Entry{type: {kind, visibility}} -> kind in kinds and visibility in [:public, :delegate]
         %Entry{} -> false
       end)}
    end
  end
end
