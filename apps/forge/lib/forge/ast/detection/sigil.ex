defmodule Forge.Ast.Detection.Sigil do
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

  defp do_detect({sigil, meta, [{:<<>>, _, segments}, _]} = ast, %Position{} = position)
       when is_atom(sigil) do
    with {:ok, delimiter_length} <- fetch_delimiter_length(meta),
         {:ok, name_length} <- fetch_sigil_name_length(sigil),
         {:ok, string_range} <-
           fetch_range(ast, delimiter_length + name_length, 0) do
      interpolation_ranges = collect_interpolation_ranges(segments)

      Range.contains?(string_range, position) and
        not Enum.any?(interpolation_ranges, &Range.contains?(&1, position))
    else
      :error -> false
    end
  end

  defp do_detect(_, _), do: false

  defp fetch_sigil_name_length(sigil) do
    case Atom.to_string(sigil) do
      "sigil_" <> name -> {:ok, String.length(name) + 1}
      _ -> :error
    end
  end
end
