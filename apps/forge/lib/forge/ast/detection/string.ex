defmodule Forge.Ast.Detection.String do
  use Forge.Ast.Detection

  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Detection
  alias Forge.Document.Position
  alias Forge.Document.Range

  @impl Detection
  def detected?(%Analysis{} = analysis, %Position{} = position) do
    # Text has no node for the cursor
    with false <- Ast.contains_cursor?(analysis.ast),
         {:ok, path} <- Ast.path_at(analysis, position) do
      {_, detected?} =
        Macro.postwalk(path, false, fn
          ast, false ->
            {ast, do_detect(ast, position)}

          ast, true ->
            {ast, true}
        end)

      detected?
    else
      _ -> false
    end
  end

  # String literals
  defp do_detect({:__block__, meta, [literal]} = ast, %Position{} = position)
       when is_binary(literal) do
    with {:ok, delimiter_length} <- fetch_delimiter_length(meta),
         {:ok, range} <- fetch_range(ast, delimiter_length, 0) do
      Range.contains?(range, position)
    else
      :error -> false
    end
  end

  # Strings with interpolation
  defp do_detect({:<<>>, meta, segments} = ast, %Position{} = position) do
    # Without a delimiter, we would have a binary match/construction instead
    with {:ok, delimiter_length} <- fetch_delimiter_length(meta),
         {:ok, string_range} <- fetch_range(ast, delimiter_length, 0) do
      interpolation_ranges = collect_interpolation_ranges(segments)

      Range.contains?(string_range, position) and
        not Enum.any?(interpolation_ranges, &Range.contains?(&1, position))
    else
      :error -> false
    end
  end

  defp do_detect(_, _), do: false
end
