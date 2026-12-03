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
          :ok | {:error, {:name_conflict, {module(), atom(), arity()}, reason()}}
  def check(%{mfa: {module, _, _}, arities: arities, sites: sites}, new_name)
      when is_atom(new_name) do
    Enum.find_value(arities, :ok, fn arity ->
      case conflict(module, new_name, arity, sites) do
        nil -> nil
        reason -> {:error, {:name_conflict, {module, new_name, arity}, reason}}
      end
    end)
  end

  defp conflict(module, new_name, arity, sites) do
    cond do
      defined?(module, new_name, arity) -> :already_defined
      imported = imported_from(sites, new_name, arity) -> {:imported, imported}
      true -> nil
    end
  end

  defp defined?(module, new_name, arity) do
    subject = Formats.mfa(module, new_name, arity)

    Enum.any?([{:function, :_}, {:macro, :_}], fn type ->
      Index.exact(subject, type: type, subtype: :definition) != []
    end)
  end

  defp imported_from(sites, new_name, arity) do
    Enum.find_value(sites, fn %{analysis: analysis, entries: entries} ->
      position = definition_position(entries)

      loaded_import(analysis, position, new_name, arity) ||
        unloaded_import(analysis, position, new_name, arity)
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

  defp unloaded_import(analysis, position, new_name, arity) do
    case Analysis.scopes_at(analysis, position) do
      [%Scope{} = scope | _] ->
        scope.imports
        |> Enum.filter(&(Position.compare(&1.range.start, position) == :lt))
        |> Enum.find_value(&exported_by_unloaded_import(&1, scope, new_name, arity))

      _ ->
        nil
    end
  end

  defp exported_by_unloaded_import(%Import{} = import, scope, new_name, arity) do
    imported_module = Aliases.resolve_at(scope, import.module, import.range.start.line)

    with false <- Loader.ensure_loaded?(imported_module),
         kinds when kinds != [] <- imported_kinds(import.selector, new_name, arity),
         true <- exports?(imported_module, kinds, new_name, arity) do
      imported_module
    else
      _ -> nil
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

  defp exports?(imported_module, kinds, name, arity) do
    imported_module
    |> Formats.mfa(name, arity)
    |> Index.exact(subtype: :definition)
    |> Enum.any?(fn
      %Entry{type: {kind, visibility}} -> kind in kinds and visibility in [:public, :delegate]
      %Entry{} -> false
    end)
  end
end
