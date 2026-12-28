defmodule Forge.Markdown.Struct do
  use Forge.Markdown

  alias Forge.Ast
  alias Forge.CodeIntelligence.Docs

  @impl Forge.Markdown
  def content(%Docs{} = docs) do
    header = docs |> header() |> String.trim() |> code_block()

    defs =
      docs
      |> defs()
      |> String.trim()
      |> code_block()

    [
      header,
      metadata(docs),
      defs,
      doc_content(docs.doc)
    ]
    |> join_sections(separator())
  end

  defp header(%Docs{module: module}), do: "%#{Ast.Module.name(module)}{}"

  defp defs(%Docs{} = docs) do
    docs.types
    |> Map.get(:t, [])
    |> sort_entries()
    |> Enum.flat_map(& &1.defs)
    |> join_sections("\n")
  end

  defp metadata(%Docs{metadata: metadata} = docs) do
    kind =
      ["**Kind:** _struct_", doc_since(metadata)]
      |> join_sections(" ")

    [
      kind,
      doc_deprecated(docs)
    ]
    |> join_sections()
  end

  defp doc_deprecated(%Docs{metadata: metadata}) do
    if metadata[:deprecated],
      do: "**This struct is deprecated. #{metadata[:deprecated]}.**",
      else: ""
  end
end
