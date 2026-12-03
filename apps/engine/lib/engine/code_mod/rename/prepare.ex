defmodule Engine.CodeMod.Rename.Prepare do
  @moduledoc """
  Handles the preparation phase of rename operations.

  The preparation phase determines:
  - Whether the entity at the cursor can be renamed
  - What the current name is
  - What range should be replaced
  """
  alias Engine.CodeIntelligence.Entity
  alias Engine.CodeMod.Rename
  alias Forge.Ast.Analysis
  alias Forge.Document.Position
  alias Forge.Document.Range

  require Logger

  @spec prepare(Analysis.t(), Position.t()) ::
          {:ok, String.t(), Range.t()}
          | {:ok, nil}
          | {:error,
             {:unsupported_rename, {module(), atom(), arity()}, Rename.Guard.reason()}
             | {:stale_reference, Path.t(), Range.t()}
             | Rename.Index.error()}
  def prepare(%Analysis{} = analysis, %Position{} = position) do
    case resolve(analysis, position) do
      {:ok, {:function, %{mfa: {_module, fun_name, _arity}}}, range} ->
        name = Atom.to_string(fun_name)
        {:ok, name, narrow_to_name(range, name)}

      {:error, {:unsupported_rename, _, _}} = error ->
        error

      {:error, {:stale_reference, _, _}} = error ->
        error

      {:error, :index_not_ready} = error ->
        error

      {:error, {:search_failed, _}} = error ->
        error

      {:error, _} ->
        {:ok, nil}
    end
  end

  # For qualified calls like `Foo.Bar.call`, `Entity.resolve` returns a range
  # covering the whole dotted expression. The actual rename only touches the
  # function name token, so narrow the range to the trailing `name` so that the
  # editor highlights and replaces only that portion.
  defp narrow_to_name(%Range{end: end_pos} = range, name) do
    new_start = %{end_pos | character: end_pos.character - String.length(name)}
    %{range | start: new_start}
  end

  @spec resolve(Analysis.t(), Position.t()) ::
          {:ok, {:function, Rename.Function.target()}, Range.t()} | {:error, term()}
  def resolve(%Analysis{} = analysis, %Position{} = position) do
    case Rename.Function.prepare(analysis, position) do
      {:ok, _entity, _range} = result -> result
      {:error, :cannot_rename_function} -> handle_unsupported_entity(analysis, position)
      {:error, _} = error -> error
    end
  end

  defp handle_unsupported_entity(analysis, position) do
    case Entity.resolve(analysis, position) do
      {:ok, other, _range} ->
        Logger.info("Unsupported entity for renaming: #{inspect(other)}")
        {:error, {:unsupported_entity, elem(other, 0)}}

      {:error, _} ->
        {:error, :nothing_to_rename}
    end
  end
end
