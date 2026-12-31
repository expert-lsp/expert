defmodule Engine.CodeMod.Rename do
  @moduledoc """
  Entry point for rename operations.

  This module provides the main API for renaming entities in Elixir code.
  It coordinates between the preparation phase and the actual rename execution.
  """
  alias Engine.CodeMod.Rename
  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range

  @spec prepare(Analysis.t(), Position.t()) ::
          {:ok, String.t(), Range.t()}
          | {:ok, nil}
          | {:error,
             {:unsupported_rename, {module(), atom(), arity()}, Rename.Guard.reason()}
             | {:stale_reference, Path.t(), Range.t()}
             | Rename.Index.error()}
  def prepare(%Analysis{} = analysis, %Position{} = position) do
    with {:error, :not_a_module} <- Rename.Module.prepare(analysis, position),
         {:error, :not_renamable} <- Rename.Function.prepare(analysis, position) do
      {:ok, nil}
    else
      {:error, :not_renamable} ->
        {:ok, nil}

      {:ok, {:module, _module}, range} ->
        {:ok, Document.fragment(analysis.document, range.start, range.end), range}

      {:ok, {:function, %{mfa: {_module, fun_name, _arity}}}, range} ->
        name = Atom.to_string(fun_name)
        {:ok, name, narrow_to_name(range, name)}

      {:error, _} = error ->
        error
    end
  end

  @reserved_words ~w(do end fn true false nil when and or not in catch rescue after else _)

  @module_name ~r/\A[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*\z/

  @spec rename(Analysis.t(), Position.t(), String.t(), boolean()) ::
          {:ok, [Document.Changes.t()]}
          | {:error,
             {:invalid_name, String.t()}
             | {:invalid_module_name, String.t()}
             | {:module_already_exists, String.t()}
             | {:file_already_exists, Path.t()}
             | {:stale_reference, Path.t(), Range.t()}
             | {:name_conflict, {module(), atom(), arity()}, Rename.Conflict.reason()}
             | {:unsupported_rename, {module(), atom(), arity()}, Rename.Guard.reason()}
             | Rename.Index.error()
             | :not_renamable}
  def rename(%Analysis{} = analysis, %Position{} = position, new_name, rename_files? \\ true) do
    case Rename.Module.prepare(analysis, position) do
      {:ok, {:module, module}, range} ->
        with :ok <- validate_module_name(new_name) do
          Rename.Module.rename(analysis, range, new_name, module, rename_files?)
        end

      {:error, :not_a_module} ->
        with :ok <- validate_name(new_name),
             {:ok, {:function, entity}, _range} <- Rename.Function.prepare(analysis, position) do
          Rename.Function.rename(new_name, entity)
        end

      {:error, :not_renamable} = error ->
        error
    end
  end

  defp narrow_to_name(%Range{end: end_pos} = range, name) do
    new_start = %{end_pos | character: end_pos.character - String.length(name)}
    %{range | start: new_start}
  end

  defp validate_name(new_name) when is_binary(new_name) do
    with false <- new_name in @reserved_words,
         true <- String.match?(new_name, ~r/\A[\p{Ll}_]/u),
         {:ok, {name, _meta, nil}} when is_atom(name) <- Code.string_to_quoted(new_name),
         :identifier <- Macro.classify_atom(name),
         true <- Atom.to_string(name) == new_name do
      :ok
    else
      _ -> {:error, {:invalid_name, new_name}}
    end
  end

  defp validate_module_name(new_name) do
    if new_name != "Elixir" and Regex.match?(@module_name, new_name),
      do: :ok,
      else: {:error, {:invalid_module_name, new_name}}
  end
end
