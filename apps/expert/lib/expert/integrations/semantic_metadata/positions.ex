defmodule Expert.Integrations.SemanticMetadata.Positions do
  @moduledoc false

  alias Forge.Document
  alias Forge.Document.Position

  def cursor(%Document{} = document, %Position{line: line, character: character}),
    do: %{line: line, character: convert(text(document, line), character, :utf8, :codepoints)}

  def fragment_cursor(%Document{} = document, %Position{line: line, character: character}),
    do: Position.new(document, line, convert(text(document, line), character, :utf8, :graphemes))

  defp text(document, line) do
    case Document.fetch_text_at(document, line) do
      {:ok, text} -> text
      :error -> ""
    end
  end

  defp convert(text, column, from, to),
    do: text |> prefix(column - 1, from) |> width(to) |> Kernel.+(1)

  # Byte columns can fall inside a multi-byte character, so we drop its incomplete bytes.
  defp prefix(text, count, :utf8) do
    case :unicode.characters_to_binary(
           binary_part(text, 0, count |> max(0) |> min(byte_size(text)))
         ) do
      {:incomplete, prefix, _rest} -> prefix
      prefix -> prefix
    end
  end

  defp width(text, :graphemes), do: String.length(text)
  defp width(text, :codepoints), do: text |> String.to_charlist() |> length()
end
