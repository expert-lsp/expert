defmodule Engine.CodeIntelligence.Hover do
  @moduledoc """
  Hover information from ElixirSense fallback.
  """

  alias ElixirSense.Core.Introspection
  alias ElixirSense.Providers.Hover.Docs
  alias Engine.CodeIntelligence.Entity
  alias Forge.Ast.Analysis
  alias Forge.CodeIntelligence
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Markdown

  @spec hover(Document.t(), Position.t()) :: {:ok, String.t(), Range.t()} | {:error, term()}
  def hover(%Document{} = document, %Position{} = position) do
    with {:ok, _, analysis} <- Document.Store.fetch(document.uri, :analysis) do
      elixir_sense_hover(analysis, position)
    end
  end

  defp elixir_sense_hover(%Analysis{} = analysis, %Position{} = position) do
    analysis = Engine.CodeIntelligence.Heex.maybe_normalize(analysis, position)

    case elixir_sense_docs(analysis, position) do
      %{docs: docs, range: range} when docs != [] ->
        markdown = format_docs(docs)
        lsp_range = to_lsp_range(analysis.document, range)
        {:ok, markdown, lsp_range}

      _ ->
        {:error, :no_doc}
    end
  end

  defp elixir_sense_docs(%Analysis{} = analysis, %Position{} = position) do
    case Entity.sigil_lookup(analysis, position) do
      {:ok, context, env, metadata} ->
        sigil_docs(context, env, metadata)

      :error ->
        analysis.document
        |> Document.to_string()
        |> ElixirSense.docs(position.line, position.character)
    end
  end

  defp sigil_docs(%{context: {:sigil, name}} = context, env, metadata) do
    case Introspection.actual_mod_fun(
           {nil, :"sigil_#{name}"},
           env,
           metadata.mods_funs_to_positions,
           metadata.types,
           context.begin,
           false
         ) do
      {module, function, true, kind} ->
        docs = Docs.get_all_docs({module, function, 2}, metadata, env, kind)
        %{docs: docs, range: Map.take(context, [:begin, :end])}

      _ ->
        nil
    end
  end

  defp format_docs([%{kind: :module} = doc]) do
    doc
    |> CodeIntelligence.Docs.from_elixir_sense()
    |> Markdown.Module.content()
  end

  defp format_docs([%{kind: :variable} = doc]) do
    doc
    |> CodeIntelligence.Variable.from_elixir_sense()
    |> Markdown.Variable.content()
  end

  defp format_docs([%{kind: :attribute} = doc]) do
    doc
    |> CodeIntelligence.ModuleAttribute.from_elixir_sense()
    |> Markdown.ModuleAttribute.content()
  end

  defp format_docs([%{kind: :keyword} = doc]) do
    doc
    |> CodeIntelligence.ReservedKeyword.from_elixir_sense()
    |> Markdown.ReservedKeyword.content()
  end

  defp format_docs(docs) do
    docs
    |> Enum.map(fn doc ->
      doc
      |> CodeIntelligence.Docs.Entry.from_elixir_sense()
      |> Markdown.Entry.content()
    end)
    |> Markdown.join_sections(Markdown.separator())
  end

  defp to_lsp_range(document, %{begin: {start_line, start_col}, end: {end_line, end_col}}) do
    Range.new(
      Position.new(document, start_line, start_col),
      Position.new(document, end_line, end_col)
    )
  end
end
