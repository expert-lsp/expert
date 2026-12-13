defmodule Expert.Integrations.SemanticMetadata.Positions do
  @moduledoc false

  alias Forge.Document
  alias Forge.Document.Position

  def cursor(%Document{} = document, %Position{line: line, character: character}),
    do: %{
      line: line,
      character: convert(text(document, line), character, :graphemes, :codepoints)
    }

  defp text(document, line) do
    case Document.fetch_text_at(document, line) do
      {:ok, text} -> text
      :error -> ""
    end
  end

  defp convert(text, column, from, to),
    do: text |> prefix(column - 1, from) |> width(to) |> Kernel.+(1)

  defp prefix(text, count, :graphemes), do: String.slice(text, 0, max(count, 0))

  defp width(text, :codepoints), do: text |> String.to_charlist() |> length()
end
