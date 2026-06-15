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

  @spec rename(Analysis.t(), Position.t(), String.t(), String.t() | nil) ::
          {:ok, [Document.Changes.t()]} | {:error, term()}
  def rename(%Analysis{} = analysis, %Position{} = position, new_name, _client_name) do
    with {:ok, {:function, entity}, _range} <- Rename.Prepare.resolve(analysis, position) do
      {:ok, Rename.Function.rename(new_name, entity)}
    end
  end
end
