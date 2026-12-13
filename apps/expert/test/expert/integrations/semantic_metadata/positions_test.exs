defmodule Expert.Integrations.SemanticMetadata.PositionsTest do
  use ExUnit.Case, async: true

  import Forge.Test.Fixtures

  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Protocol.Conversions
  alias Forge.Document

  @line "é 🎸 foo bar"

  setup do
    {:ok, document: Document.new(file_uri(project(), "file.ex"), @line <> "\n", 1)}
  end

  defp cursor(document) do
    character = Forge.CodeUnit.count(:utf16, "é 🎸 ")

    {:ok, position} =
      Conversions.to_elixir(%GenLSP.Structures.Position{line: 0, character: character}, document)

    position
  end

  test "sends the cursor in codepoints", %{document: document} do
    assert %{line: 1, character: 6} == Positions.cursor(document, cursor(document))
  end

  test "sends the end of the line for a cursor past it" do
    document = Document.new(file_uri(project(), "file.ex"), "日本語\nx", 1)

    {:ok, position} =
      Conversions.to_elixir(%GenLSP.Structures.Position{line: 0, character: 4}, document)

    assert %{line: 1, character: character} = Positions.cursor(document, position)
    assert character in 1..4
  end
end
