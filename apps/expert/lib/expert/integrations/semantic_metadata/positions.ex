defmodule Expert.Integrations.SemanticMetadata.Positions do
  @moduledoc false

  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range

  def cursor(%Document{} = document, %Position{line: line, character: character}),
    do: %{
      line: line,
      character: convert(text(document, line), character, :graphemes, :codepoints)
    }

  def range(%Document{} = document, %Range{start: start, end: stop}) do
    %{start: cursor(document, start), end: cursor(document, stop)}
  end

  def to_range(%Document{} = document, %{start: start, end: stop}) do
    start = to_position(document, start)
    stop = to_position(document, stop)

    if Position.compare(start, stop) == :gt,
      do: raise(ArgumentError, "a range ends before its start")

    Range.new(start, stop)
  end

  def completion_range(_document, _cursor, nil), do: nil

  def completion_range(%Document{} = document, %Position{} = cursor, %{
        start: %{line: line, character: start_character},
        end: %{line: line, character: end_character}
      })
      when is_integer(line) and is_integer(start_character) and is_integer(end_character) and
             start_character <= end_character do
    %{character: character} = cursor(document, cursor)

    if line == cursor.line and start_character <= character and character <= end_character do
      text = text(document, line)

      {line, convert(text, start_character, :codepoints, :graphemes),
       convert(text, end_character, :codepoints, :graphemes)}
    end
  end

  def delegated(%Analysis{document: document}, source, %Position{} = position) do
    delegated = Document.new(document.uri, source, document.version, "elixir")
    {Ast.analyze(delegated), to_position(delegated, cursor(document, position))}
  end

  def from_delegated(nil, _delegated, _document), do: nil

  def from_delegated(
        %Range{start: start, end: stop},
        %Document{} = delegated,
        %Document{} = document
      ) do
    Range.new(
      to_position(document, cursor(delegated, start)),
      to_position(document, cursor(delegated, stop))
    )
  end

  defp to_position(document, %{line: line, character: character})
       when is_integer(line) and is_integer(character) do
    {:ok, text} = Document.fetch_text_at(document, line)
    Position.new(document, line, convert(text, character, :codepoints, :graphemes))
  end

  defp text(document, line) do
    case Document.fetch_text_at(document, line) do
      {:ok, text} -> text
      :error -> ""
    end
  end

  defp convert(text, column, from, to),
    do: text |> prefix(column - 1, from) |> width(to) |> Kernel.+(1)

  defp prefix(text, count, :graphemes), do: String.slice(text, 0, max(count, 0))

  defp prefix(text, count, :codepoints),
    do: text |> String.to_charlist() |> Enum.take(max(count, 0)) |> List.to_string()

  defp width(text, :graphemes), do: String.length(text)
  defp width(text, :codepoints), do: text |> String.to_charlist() |> length()
end
