defmodule Forge.Markdown.Entry do
  use Forge.Markdown

  alias Forge.Ast
  alias Forge.CodeIntelligence.Docs

  @impl Forge.Markdown
  def content(%Docs.Entry{} = entry) do
    header = entry |> header() |> String.trim() |> code_block()

    defs =
      entry
      |> defs()
      |> String.trim()
      |> code_block()

    [
      header,
      metadata(entry),
      defs,
      doc_content(entry.doc)
    ]
    |> join_sections(separator())
  end

  @one_line_header_cutoff 50

  defp header(%Docs.Entry{signature: [signature | _]} = entry) do
    module_name = Ast.Module.name(entry.module)

    case {module_name, last_module_name(module_name)} do
      {"nil", _} ->
        signature

      {module_name, module_name} ->
        "#{module_name}.#{signature}"

      {module_name, last_module_name} ->
        one_line_header = "#{module_name}.#{signature}"

        if String.length(one_line_header) >= @one_line_header_cutoff do
          "#{last_module_name}.#{signature}\n\n#{module_name}"
        else
          one_line_header
        end
    end
  end

  defp last_module_name(module_name) do
    module_name
    |> String.split(".")
    |> List.last()
  end

  defp metadata(%Docs.Entry{metadata: metadata} = entry) do
    kind =
      [kind(entry), doc_since(metadata)]
      |> join_sections(" ")

    [kind, doc_deprecated(entry)]
    |> join_sections()
  end

  defp kind(%Docs.Entry{kind: kind, metadata: metadata}) do
    kind = if metadata[:guard], do: "guard", else: kind
    "**Kind:** _#{kind}_"
  end

  defp doc_deprecated(%Docs.Entry{kind: kind, metadata: metadata}) do
    cond do
      metadata[:deprecated] && metadata[:guard] ->
        "**This guard is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] ->
        "**This #{kind} is deprecated. #{metadata[:deprecated]}.**"

      true ->
        ""
    end
  end

  defp defs(%Docs.Entry{kind: :type, metadata: %{opaque: true}} = entry) do
    Enum.map_join(entry.defs, "\n", fn def ->
      def
      |> String.split("::", parts: 2)
      |> List.first()
      |> String.trim()
    end)
  end

  defp defs(%Docs.Entry{} = entry) do
    Enum.join(entry.defs, "\n")
  end
end
