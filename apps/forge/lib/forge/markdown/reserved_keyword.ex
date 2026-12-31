defmodule Forge.Markdown.ReservedKeyword do
  use Forge.Markdown

  alias Forge.CodeIntelligence.ReservedKeyword

  @impl Forge.Markdown
  def content(%ReservedKeyword{} = keyword) do
    header = keyword.name |> String.trim() |> code_block()

    [
      header,
      "**Kind:** _reserved keyword_",
      doc_content(keyword.doc)
    ]
    |> join_sections(separator())
  end
end
