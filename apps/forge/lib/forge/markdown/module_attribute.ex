defmodule Forge.Markdown.ModuleAttribute do
  import Forge.Markdown

  alias Forge.CodeIntelligence.ModuleAttribute

  def content(%ModuleAttribute{} = module_attribute) do
    header = module_attribute.definition |> String.trim() |> code_block()

    [
      header,
      "**Kind:** _module attribute_",
      doc_content(module_attribute.doc)
    ]
    |> join_sections(separator())
  end
end
