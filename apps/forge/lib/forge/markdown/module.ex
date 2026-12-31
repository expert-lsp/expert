defmodule Forge.Markdown.Module do
  use Forge.Markdown

  alias Forge.Ast
  alias Forge.CodeIntelligence.Docs

  @impl Forge.Markdown
  def content(%Docs{} = docs) do
    header = docs |> header() |> String.trim() |> code_block()

    protocol? = protocol?(docs)

    callbacks_header =
      cond do
        protocol? and map_size(docs.callbacks) > 1 -> "Functions"
        protocol? -> "Function"
        map_size(docs.callbacks) > 1 -> "Callbacks"
        true -> "Callback"
      end

    callbacks =
      docs
      |> callbacks()
      |> section(header: callbacks_header)

    module_docs =
      [doc_content(docs.doc), callbacks]
      |> join_sections()

    [
      header,
      metadata(docs),
      module_docs
    ]
    |> join_sections(separator())
  end

  defp header(%Docs{module: module}), do: Ast.Module.name(module)

  defp callbacks(%Docs{} = docs) do
    if protocol?(docs) do
      docs.functions_and_macros
      |> Map.values()
      |> List.flatten()
      |> sort_entries()
      |> Enum.filter(fn %Docs.Entry{} = entry ->
        docs.callbacks
        |> Map.get(entry.name, [])
        |> MapSet.new(& &1.arity)
        |> MapSet.member?(entry.arity)
      end)
      |> Enum.map_join("\n", fn %Docs.Entry{} = entry ->
        header =
          entry
          |> protocol_defs()
          |> String.trim()
          |> code_block()

        [header, doc_content(entry.doc)]
        |> join_sections()
      end)
    else
      docs.callbacks
      |> Map.values()
      |> List.flatten()
      |> sort_entries()
      |> Enum.map_join("\n", fn %Docs.Entry{} = entry ->
        header =
          entry.defs
          |> Enum.join("\n")
          |> code_block()

        [header, doc_content(entry.doc)]
        |> join_sections()
      end)
    end
  end

  defp behaviour?(%Docs{} = docs), do: map_size(docs.callbacks) > 0

  defp protocol?(%Docs{metadata: metadata}) do
    Protocol in Map.get(metadata, :behaviours, [])
  end

  defp exception?(%Docs{metadata: metadata}) do
    Exception in Map.get(metadata, :behaviours, [])
  end

  defp protocol_defs(%Docs.Entry{} = entry) do
    join_sections(entry.defs ++ ["def #{entry.signature}"], "\n")
  end

  defp metadata(%Docs{metadata: metadata} = docs) do
    kind = [kind(docs), doc_since(metadata)] |> join_sections(" ")

    [
      kind,
      doc_deprecated(docs),
      behaviours(docs)
    ]
    |> join_sections()
  end

  defp kind(%Docs{} = docs) do
    cond do
      protocol?(docs) -> "**Kind:** _protocol_"
      exception?(docs) -> "**Kind:** _exception_"
      behaviour?(docs) -> "**Kind:** _behaviour_"
      true -> "**Kind:** _module_"
    end
  end

  defp doc_deprecated(%Docs{metadata: metadata} = docs) do
    cond do
      metadata[:deprecated] && protocol?(docs) ->
        "**This protocol is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] && exception?(docs) ->
        "**This exception is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] && behaviour?(docs) ->
        "**This behaviour is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] ->
        "**This module is deprecated. #{metadata[:deprecated]}.**"

      true ->
        ""
    end
  end

  defp behaviours(%Docs{metadata: metadata}) do
    with [_ | _] = behaviours <- metadata[:behaviours],
         [_ | _] = names <- behaviour_names(behaviours) do
      "**Implements:** #{Enum.join(names, ", ")}"
    else
      _ -> ""
    end
  end

  defp behaviour_names(behaviours) do
    for behaviour <- behaviours, behaviour not in [Protocol, Exception] do
      "`#{Ast.Module.name(behaviour)}`"
    end
  end
end
