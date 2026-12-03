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
          {:ok, String.t(), Range.t()} | {:ok, nil} | {:error, term()}
  defdelegate prepare(analysis, position), to: Rename.Prepare

  @reserved_words ~w(do end fn true false nil when and or not in catch rescue after else _)

  @spec rename(Analysis.t(), Position.t(), String.t()) ::
          {:ok, [Document.Changes.t()]}
          | {:error,
             {:invalid_name, String.t()}
             | {:stale_reference, Path.t(), Range.t()}
             | {:name_conflict, {module(), atom(), arity()}, Rename.Conflict.reason()}
             | {:unsupported_rename, {module(), atom(), arity()}, Rename.Guard.reason()}
             | Rename.Index.error()
             | {:unsupported_entity, atom()}
             | :nothing_to_rename}
  def rename(%Analysis{} = analysis, %Position{} = position, new_name) do
    with :ok <- validate_name(new_name),
         {:ok, {:function, entity}, _range} <- Rename.Prepare.resolve(analysis, position) do
      Rename.Function.rename(new_name, entity)
    end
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
end
