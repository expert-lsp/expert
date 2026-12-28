defmodule Forge.Markdown.ReservedKeyword do
  import Forge.Markdown

  alias Forge.CodeIntelligence.ReservedKeyword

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
