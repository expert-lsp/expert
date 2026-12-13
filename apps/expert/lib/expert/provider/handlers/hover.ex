defmodule Expert.Provider.Handlers.Hover do
  @behaviour Expert.Provider.Handler

  alias Expert.CodeIntelligence.Hex
  alias Expert.CodeIntelligence.References
  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Integrations
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Provider.Markdown
  alias Expert.Search.Store
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.CodeIntelligence.Docs
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Project
  alias Forge.Search.Indexer.Entry
  alias GenLSP.Requests
  alias GenLSP.Structures

  @impl Expert.Provider.Handler
  def handle(
        %Requests.TextDocumentHover{params: %Structures.HoverParams{} = params},
        %Context{} = context
      ) do
    %Context{document: document, project: project} = context

    maybe_hover =
      with {:ok, _document, %Ast.Analysis{} = analysis} <-
             Document.Store.fetch(document.uri, :analysis),
           nil <- hex_hover(document, analysis, params.position, project) do
        cursor = SemanticMetadata.cursor(project, analysis, params.position)
        integration_hovers = integration_hovers(project, analysis, params.position)
        generic_hover = generic_hover(project, document, analysis, params.position)
        combine_hovers(SemanticMetadata.hover(cursor), integration_hovers, generic_hover)
      else
        %Structures.Hover{} = hover ->
          hover

        _ ->
          combine_hovers([], [], elixir_sense_hover(project, document, params.position))
      end

    {:ok, maybe_hover}
  end

  defp integration_hovers(project, analysis, position) do
    case Env.new(project, analysis, position) do
      {:ok, env} -> Integrations.hover(env)
      _ -> []
    end
  end

  defp generic_hover(project, document, analysis, position) do
    with {:ok, entity, range} <- resolve_entity(project, analysis, position),
         {:ok, markdown} <- hover_content(entity, project) do
      {:ok, markdown, range}
    else
      {:error, reason} when reason in [:no_code, :no_doc, :no_type] -> nil
      :error -> nil
      _ -> elixir_sense_hover(project, document, position)
    end
  end

  defp combine_hovers(semantic_hovers, integration_hovers, generic_hover) do
    hovers =
      Enum.uniq_by(
        semantic_hovers ++ prepend_hover(integration_hovers, generic_hover),
        &elem(&1, 0)
      )

    case hovers do
      [] ->
        nil

      [{markdown, range}] ->
        %Structures.Hover{contents: Markdown.to_content(markdown), range: range}

      hovers ->
        markdown =
          hovers |> Enum.map(&elem(&1, 0)) |> Markdown.join_sections(Markdown.separator())

        range = hovers |> List.first() |> elem(1)
        %Structures.Hover{contents: Markdown.to_content(markdown), range: range}
    end
  end

  defp prepend_hover(hovers, {:ok, markdown, range}), do: [{markdown, range} | hovers]
  defp prepend_hover(hovers, nil), do: hovers

  defp hex_hover(%Document{} = document, analysis, %Position{} = position, project) do
    with true <- Hex.project_file?(project, document),
         {:ok, markdown} <- Hex.Hover.content(analysis, position, project) do
      %Structures.Hover{contents: Markdown.to_content(markdown)}
    else
      _ -> nil
    end
  end

  defp resolve_entity(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    with :error <- References.indexed_call(project, analysis, position) do
      EngineApi.resolve_entity(project, analysis, position)
    end
  end

  defp elixir_sense_hover(project, document, position) do
    case EngineApi.hover(project, document, position) do
      {:ok, markdown, range} -> {:ok, markdown, range}
      {:error, _} -> nil
    end
  end

  defp hover_content({kind, module}, %Project{} = project) when kind in [:module, :struct] do
    case EngineApi.docs(project, module, exclude_hidden: false) do
      {:ok, %Docs{} = module_docs} ->
        header = module_header(kind, module_docs)
        types = module_header_types(kind, module_docs)

        additional_sections = [
          module_doc(module_docs.doc),
          module_footer(kind, module_docs)
        ]

        if Enum.all?([types | additional_sections], &empty?/1) do
          {:error, :no_doc}
        else
          header_block = "#{header}\n\n#{types}" |> String.trim() |> Markdown.code_block()
          {:ok, Markdown.join_sections([header_block | additional_sections])}
        end

      _ ->
        {:error, :not_found}
    end
  end

  defp hover_content({:call, module, fun, arity}, %Project{} = project) do
    {target_module, target_fun, target_arity, indexed?, resolved_delegate?} =
      resolve_call_target(project, module, fun, arity)

    with {:ok, %Docs{} = module_docs} <- EngineApi.docs(project, target_module),
         {:ok, entries} <- Map.fetch(module_docs.functions_and_macros, target_fun) do
      sections =
        entries
        |> Enum.sort_by(& &1.arity)
        |> Enum.filter(&(&1.arity >= target_arity))
        |> Enum.map(&entry_content/1)

      {:ok, Markdown.join_sections(sections, Markdown.separator())}
    else
      :error when indexed? and not resolved_delegate? ->
        :error

      _ ->
        {:error, :not_found}
    end
  end

  defp hover_content({:type, module, type, arity}, %Project{} = project) do
    with {:ok, %Docs{} = module_docs} <- EngineApi.docs(project, module),
         {:ok, entries} <- Map.fetch(module_docs.types, type) do
      case Enum.find(entries, &(&1.arity == arity)) do
        %Docs.Entry{} = entry ->
          {:ok, entry_content(entry)}

        _ ->
          {:error, :no_type}
      end
    end
  end

  defp hover_content({:module_attribute, module, attribute_name}, %Project{} = project) do
    case module_attribute_definition_text(project, module, attribute_name) do
      {:ok, definition_text} ->
        {:ok, Markdown.code_block(definition_text)}

      {:error, _} ->
        # Fall back to just showing the attribute name
        {:ok, Markdown.code_block("@#{attribute_name}")}
    end
  end

  defp hover_content(type, _) do
    {:error, {:unsupported, type}}
  end

  defp resolve_call_target(project, module, fun, arity) do
    Store.resolve_mfa(project, module, fun, arity)
  end

  defp module_header(:module, %Docs{module: module}) do
    Ast.Module.name(module)
  end

  defp module_header(:struct, %Docs{module: module}) do
    "%#{Ast.Module.name(module)}{}"
  end

  defp module_header_types(:module, %Docs{}), do: ""

  defp module_header_types(:struct, %Docs{} = docs) do
    docs.types
    |> Map.get(:t, [])
    |> sort_entries()
    |> Enum.flat_map(& &1.defs)
    |> Enum.join("\n\n")
  end

  defp module_doc(s) when is_binary(s), do: s
  defp module_doc(_), do: nil

  defp module_footer(:module, docs) do
    callbacks = format_callbacks(docs.callbacks)

    if !empty?(callbacks) do
      Markdown.section(callbacks, header: "Callbacks")
    end
  end

  defp module_footer(:struct, _docs), do: nil

  defp entry_content(%Docs.Entry{kind: fn_or_macro} = entry)
       when fn_or_macro in [:function, :macro] do
    call_header = call_header(entry)
    specs = Enum.map_join(entry.defs, "\n", &("@spec " <> &1))

    header =
      [call_header, specs]
      |> Markdown.join_sections()
      |> String.trim()
      |> Markdown.code_block()

    Markdown.join_sections([header, entry_doc_content(entry.doc)])
  end

  defp entry_content(%Docs.Entry{kind: :type} = entry) do
    header =
      Markdown.code_block("""
      #{call_header(entry)}

      #{type_defs(entry)}\
      """)

    Markdown.join_sections([header, entry_doc_content(entry.doc)])
  end

  defp module_attribute_definition_text(%Project{} = project, module, attribute_name) do
    case Store.exact(project, "@#{attribute_name}", type: :module_attribute, subtype: :definition) do
      {:ok, []} ->
        {:error, :no_definition}

      {:ok, entries} ->
        entries
        |> filter_entries_by_module(module)
        |> fetch_first_definition_text(project)

      error ->
        error
    end
  end

  defp filter_entries_by_module(entries, nil), do: entries

  defp filter_entries_by_module(entries, module) do
    module_hint = module |> Module.split() |> List.last() |> Macro.underscore()

    filtered =
      Enum.filter(entries, fn %Entry{path: path} ->
        String.contains?(String.downcase(path), module_hint)
      end)

    if filtered == [], do: entries, else: filtered
  end

  defp fetch_first_definition_text([], _project), do: {:error, :no_definition}

  defp fetch_first_definition_text([%Entry{path: path, range: range} | _], project) do
    uri = Document.Path.ensure_uri(path)

    case EngineApi.call(project, Document.Store, :open_temporary, [uri]) do
      {:ok, document} ->
        text = Document.fragment(document, range.start, range.end)
        {:ok, String.trim(text)}

      error ->
        error
    end
  end

  @one_line_header_cutoff 50

  defp call_header(%Docs.Entry{kind: :type} = entry) do
    module_name = Ast.Module.name(entry.module)

    one_line_header = "#{module_name}.#{entry.name}/#{entry.arity}"

    two_line_header =
      "#{last_module_name(module_name)}.#{entry.name}/#{entry.arity}\n#{module_name}"

    if String.length(one_line_header) >= @one_line_header_cutoff do
      two_line_header
    else
      one_line_header
    end
  end

  defp call_header(%Docs.Entry{kind: maybe_macro} = entry) do
    [signature | _] = entry.signature
    module_name = Ast.Module.name(entry.module)

    macro_prefix =
      if maybe_macro == :macro do
        "(macro) "
      else
        ""
      end

    one_line_header = "#{macro_prefix}#{module_name}.#{signature}"

    two_line_header =
      "#{macro_prefix}#{last_module_name(module_name)}.#{signature}\n#{module_name}"

    if String.length(one_line_header) >= @one_line_header_cutoff do
      two_line_header
    else
      one_line_header
    end
  end

  defp last_module_name(module_name) do
    module_name
    |> String.split(".")
    |> List.last()
  end

  defp type_defs(%Docs.Entry{metadata: %{opaque: true}} = entry) do
    Enum.map_join(entry.defs, "\n", fn def ->
      def
      |> String.split("::", parts: 2)
      |> List.first()
      |> String.trim()
    end)
  end

  defp type_defs(%Docs.Entry{} = entry) do
    Enum.join(entry.defs, "\n")
  end

  defp format_callbacks(callbacks) do
    callbacks
    |> Map.values()
    |> List.flatten()
    |> sort_entries()
    |> Enum.map_join("\n", fn %Docs.Entry{} = entry ->
      header =
        entry.defs
        |> Enum.map_join("\n", &("@callback " <> &1))
        |> Markdown.code_block()

      if is_binary(entry.doc) do
        """
        #{header}
        #{entry_doc_content(entry.doc)}
        """
      else
        header
      end
    end)
  end

  defp entry_doc_content(s) when is_binary(s), do: String.trim(s)
  defp entry_doc_content(_), do: nil

  defp sort_entries(entries) do
    Enum.sort_by(entries, &{&1.name, &1.arity})
  end

  defp empty?(empty) when empty in [nil, "", []], do: true
  defp empty?(_), do: false
end
