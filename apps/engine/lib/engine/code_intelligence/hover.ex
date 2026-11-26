defmodule Engine.CodeIntelligence.Hover do
  @moduledoc """
  Hover information with ElixirSense fallback.
  """

  alias Forge.Ast.Analysis
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range

  @spec hover(Document.t(), Position.t()) :: {:ok, String.t(), Range.t()} | {:error, term()}
  def hover(%Document{} = document, %Position{} = position) do
    with {:ok, _, analysis} <- Document.Store.fetch(document.uri, :analysis) do
      elixir_sense_hover(analysis, position)
    end
  end

  defp elixir_sense_hover(%Analysis{} = analysis, %Position{} = position) do
    analysis = Engine.CodeIntelligence.Heex.maybe_normalize(analysis, position)

    analysis.document
    |> Document.to_string()
    |> ElixirSense.docs(position.line, position.character)
    |> case do
      %{docs: docs, range: range} when docs != [] ->
        markdown = format_docs(docs)
        lsp_range = to_lsp_range(analysis.document, range)
        {:ok, markdown, lsp_range}

      _ ->
        {:error, :no_doc}
    end
  end

  defp format_docs(docs) do
    docs
    |> Enum.map(&format_doc/1)
    |> join_sections(separator())
  end

  defp format_doc(%{kind: :module, module: mod, metadata: metadata, docs: docs}) do
    header = mod |> header(:module) |> String.trim() |> code_block()
    docs = docs |> doc_content() |> section(header: "Documentation", header_level: 1)

    [header, metadata(metadata, :module), docs] |> join_sections(separator())
  end

  defp format_doc(%{
         kind: kind,
         module: mod,
         function: fun,
         arity: _arity,
         args: args,
         metadata: metadata,
         specs: specs,
         docs: docs
       })
       when kind in [:function, :macro] do
    header = {mod, fun, args} |> header(kind) |> String.trim() |> code_block()
    defs_header = if Enum.count_until(specs, 2) > 1, do: "Specs", else: "Spec"

    defs =
      specs
      |> defs()
      |> String.trim()
      |> code_block()
      |> section(header: defs_header, header_level: 1)

    docs = docs |> doc_content() |> section(header: "Documentation", header_level: 1)

    [header, metadata(metadata, kind), defs, docs] |> join_sections(separator())
  end

  defp format_doc(%{
         kind: :type,
         module: mod,
         type: type,
         arity: _arity,
         args: args,
         metadata: metadata,
         spec: spec,
         docs: docs
       }) do
    header = {mod, type, args} |> header(:type) |> String.trim() |> code_block()

    defs =
      spec
      |> defs()
      |> String.trim()
      |> code_block()
      |> section(header: "Definition", header_level: 1)

    docs = docs |> doc_content() |> section(header: "Documentation", header_level: 1)

    [header, metadata(metadata, :type), defs, docs] |> join_sections(separator())
  end

  defp format_doc(%{kind: :variable, name: name, type: _type}) do
    header = name |> header(:variable) |> String.trim() |> code_block()

    [header, kind(:variable)] |> join_sections(separator())
  end

  defp format_doc(%{kind: :attribute, name: name, docs: docs}) do
    header = name |> header(:attribute) |> String.trim() |> code_block()
    docs = docs |> doc_content() |> section(header: "Documentation", header_level: 1)

    [header, kind(:attribute), docs] |> join_sections(separator())
  end

  defp format_doc(%{kind: :keyword, name: name, docs: docs}) do
    header = name |> header(:keyword) |> String.trim() |> code_block()
    docs = docs |> doc_content() |> section(header: "Documentation", header_level: 1)

    [header, kind(:keyword), docs] |> join_sections(separator())
  end

  defp format_doc(_), do: nil

  @one_line_header_cutoff 50

  defp header(mod, :module), do: inspect(mod)

  defp header({mod, name, args}, kind) when kind in [:function, :macro, :type] do
    signature = "#{name}(#{Enum.join(args, ", ")})"
    mod = inspect(mod)

    case {mod, last_module_name(mod)} do
      {"nil", _} ->
        signature

      {module_name, module_name} ->
        "#{module_name}.#{signature}"

      {module_name, last_module_name} ->
        one_line_header = "#{module_name}.#{signature}"

        if String.length(one_line_header) >= @one_line_header_cutoff do
          "#{module_name}\n\n#{last_module_name}.#{signature}"
        else
          one_line_header
        end
    end
  end

  defp header(name, kind) when kind in [:variable, :keyword], do: name
  defp header(name, :attribute), do: "@#{name}"
  defp header(_name, _kind), do: ""

  defp last_module_name(module_name) do
    module_name
    |> String.split(".")
    |> List.last()
  end

  defp metadata(metadata, kind) do
    kind_signature =
      [kind(metadata, kind), doc_since(metadata)]
      |> join_sections(" ")

    [
      kind_signature,
      doc_deprecated(metadata, kind),
      behaviours(metadata)
    ]
    |> join_sections()
  end

  defp kind(:attribute), do: "**Kind:** _module attribute_"
  defp kind(:keyword), do: "**Kind:** _reserved keyword_"
  defp kind(kind), do: "**Kind:** _#{kind}_"

  defp kind(metadata, kind) do
    cond do
      protocol?(metadata) -> "**Kind:** _protocol_"
      exception?(metadata) -> "**Kind:** _exception_"
      metadata[:guard] -> "**Kind:** _guard_"
      true -> "**Kind:** _#{kind}_"
    end
  end

  defp doc_content(s) when is_binary(s), do: String.trim(s)
  defp doc_content(_), do: nil

  defp doc_since(%{since: nil}), do: ""
  defp doc_since(%{since: ""}), do: ""
  defp doc_since(%{since: version}), do: "(_since_ `#{version}`)"
  defp doc_since(_metadata), do: ""

  defp doc_deprecated(metadata, kind) do
    cond do
      metadata[:deprecated] && protocol?(metadata) ->
        "**This protocol is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] && exception?(metadata) ->
        "**This exception is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] && metadata[:guard] ->
        "**This guard is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] ->
        "**This #{kind} is deprecated. #{metadata[:deprecated]}.**"

      true ->
        ""
    end
  end

  defp behaviours(metadata) do
    with [_ | _] = behaviours <- metadata[:behaviours],
         [_ | _] = names <- behaviour_names(behaviours) do
      "**Implements:** #{Enum.join(names, ", ")}"
    else
      _ -> ""
    end
  end

  defp behaviour_names(behaviours) do
    for behaviour <- behaviours, behaviour not in [Protocol, Exception] do
      "`#{inspect(behaviour)}`"
    end
  end

  defp defs(specs) when is_list(specs), do: Enum.join(specs, "\n")
  defp defs(spec) when is_binary(spec), do: spec
  defp defs(_), do: ""

  defp protocol?(metadata), do: Protocol in Map.get(metadata, :behaviours, [])
  defp exception?(metadata), do: Exception in Map.get(metadata, :behaviours, [])

  defp to_lsp_range(document, %{begin: {start_line, start_col}, end: {end_line, end_col}}) do
    Range.new(
      Position.new(document, start_line, start_col),
      Position.new(document, end_line, end_col)
    )
  end

  defp code_block(content, opts \\ [])
  defp code_block("", _opts), do: ""

  defp code_block(content, opts) do
    lang = Keyword.get(opts, :lang, "elixir")

    """
    ```#{lang}
    #{content}
    ```
    """
  end

  defp section(nil, _opts), do: ""
  defp section("", _opts), do: ""

  defp section(content, opts) do
    header = Keyword.fetch!(opts, :header)
    header_level = Keyword.get(opts, :header_level, 2)

    """
    #{String.duplicate("#", header_level)} #{header}

    #{content}
    """
  end

  defp join_sections(sections, joiner \\ "\n\n") do
    with_rules =
      sections
      |> Stream.filter(&(is_binary(&1) and &1 != ""))
      |> Stream.map(&String.trim/1)
      |> Enum.intersperse(joiner)

    case with_rules do
      [] -> ""
      _ -> IO.iodata_to_binary([with_rules, "\n"])
    end
  end

  defp separator do
    "\n\n---\n\n"
  end
end
