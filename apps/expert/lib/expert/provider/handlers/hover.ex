defmodule Expert.Provider.Handlers.Hover do
  @behaviour Expert.Provider.Handler

  alias Expert.CodeIntelligence.Hex
  alias Expert.CodeIntelligence.References
  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Integrations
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
        integration_hovers = integration_hovers(project, analysis, params.position)
        generic_hover = generic_hover(project, document, analysis, params.position)
        combine_hovers(integration_hovers, generic_hover)
      else
        %Structures.Hover{} = hover ->
          hover

        _ ->
          combine_hovers([], elixir_sense_hover(project, document, params.position))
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

  defp combine_hovers(integration_hovers, generic_hover) do
    hovers =
      integration_hovers
      |> prepend_hover(generic_hover)
      |> Enum.uniq_by(&elem(&1, 0))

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
      {:ok, %Docs{} = module_docs} -> {:ok, module_content(module_docs, kind)}
      _ -> {:error, :not_found}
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
      sections =
        entries
        |> Enum.sort_by(& &1.arity)
        |> Enum.filter(&(&1.arity >= arity))
        |> Enum.map(&entry_content/1)

      {:ok, Markdown.join_sections(sections, Markdown.separator())}
    end
  end

  defp hover_content({:module_attribute, module, attribute_name}, %Project{} = project) do
    with false <- reserved_attribute?(attribute_name),
         {:ok, definition_text} <-
           module_attribute_definition_text(project, module, attribute_name) do
      {:ok, attribute_content(definition_text)}
    else
      true ->
        # Fall back to using ElixirSense for reserved attributes
        {:error, :reserved}

      {:error, _} ->
        # Fall back to just showing the attribute name
        {:ok, attribute_content("@#{attribute_name}")}
    end
  end

  defp hover_content(type, _) do
    {:error, {:unsupported, type}}
  end

  defp resolve_call_target(project, module, fun, arity) do
    Store.resolve_mfa(project, module, fun, arity)
  end

  defp module_content(%Docs{} = docs, kind) do
    module_header = docs |> module_header(kind) |> String.trim() |> Markdown.code_block()

    module_defs_header =
      if docs.types |> Map.get(:t, []) |> Enum.count_until(2) > 1,
        do: "Definitions",
        else: "Definition"

    module_defs =
      docs
      |> module_defs(kind)
      |> String.trim()
      |> Markdown.code_block()
      |> Markdown.section(header: module_defs_header, header_level: 1)

    protocol? = protocol?(docs, kind)

    module_callbacks_header =
      cond do
        protocol? and map_size(docs.callbacks) > 1 -> "Functions"
        protocol? -> "Function"
        map_size(docs.callbacks) > 1 -> "Callbacks"
        true -> "Callback"
      end

    module_callbacks =
      docs
      |> module_callbacks(kind)
      |> Markdown.section(header: module_callbacks_header)

    module_docs =
      [entry_doc_content(docs.doc), module_callbacks]
      |> Markdown.join_sections()
      |> Markdown.section(header: "Documentation", header_level: 1)

    [
      module_header,
      module_metadata(docs, kind),
      module_defs,
      module_docs
    ]
    |> Markdown.join_sections(Markdown.separator())
  end

  defp module_header(%Docs{module: module}, :module) do
    Ast.Module.name(module)
  end

  defp module_header(%Docs{module: module}, :struct) do
    "%#{Ast.Module.name(module)}{}"
  end

  defp module_defs(%Docs{}, :module), do: ""

  defp module_defs(%Docs{} = docs, :struct) do
    docs.types
    |> Map.get(:t, [])
    |> sort_entries()
    |> Enum.flat_map(& &1.defs)
    |> Enum.join("\n\n")
  end

  defp module_callbacks(%Docs{} = docs, :module) do
    if protocol?(docs, :module) do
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
          |> Markdown.code_block()

        Markdown.join_sections([header, entry_doc_content(entry.doc)])
      end)
    else
      docs.callbacks
      |> Map.values()
      |> List.flatten()
      |> sort_entries()
      |> Enum.map_join("\n", fn %Docs.Entry{} = entry ->
        header =
          entry
          |> entry_defs()
          |> String.trim()
          |> Markdown.code_block()

        Markdown.join_sections([header, entry_doc_content(entry.doc)])
      end)
    end
  end

  defp module_callbacks(_docs, :struct), do: ""

  defp behaviour?(%Docs{} = docs, :module), do: map_size(docs.callbacks) > 0
  defp behaviour?(%Docs{}, :struct), do: false

  defp protocol?(%Docs{metadata: metadata}, :module) do
    Protocol in Map.get(metadata, :behaviours, [])
  end

  defp protocol?(%Docs{}, :struct), do: false

  defp exception?(%Docs{metadata: metadata}, :module) do
    Exception in Map.get(metadata, :behaviours, [])
  end

  defp exception?(%Docs{}, :struct), do: false

  defp protocol_defs(%Docs.Entry{} = entry) do
    [entry_defs(entry), "def #{entry_signature(entry)}"]
    |> Markdown.join_sections("\n")
  end

  defp module_metadata(%Docs{metadata: metadata} = docs, kind) do
    module_kind =
      [module_kind(docs, kind), entry_doc_since(metadata)]
      |> Markdown.join_sections(" ")

    [
      module_kind,
      module_doc_deprecated(docs, kind),
      module_behaviours(docs, kind)
    ]
    |> Markdown.join_sections()
  end

  defp module_kind(%Docs{} = docs, kind) do
    cond do
      protocol?(docs, kind) -> "**Kind:** _protocol_"
      exception?(docs, kind) -> "**Kind:** _exception_"
      behaviour?(docs, kind) -> "**Kind:** _behaviour_"
      true -> "**Kind:** _#{kind}_"
    end
  end

  defp module_doc_deprecated(%Docs{metadata: metadata} = docs, kind) do
    cond do
      metadata[:deprecated] && protocol?(docs, kind) ->
        "**This protocol is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] && exception?(docs, kind) ->
        "**This exception is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] && behaviour?(docs, kind) ->
        "**This behaviour is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] ->
        "**This #{kind} is deprecated. #{metadata[:deprecated]}.**"

      true ->
        ""
    end
  end

  defp module_behaviours(%Docs{metadata: metadata}, :module) do
    with [_ | _] = behaviours <- metadata[:behaviours],
         [_ | _] = names <- behaviour_names(behaviours) do
      "**Implements:** #{Enum.join(names, ", ")}"
    else
      _ -> ""
    end
  end

  defp module_behaviours(%Docs{}, :struct), do: ""

  defp behaviour_names(behaviours) do
    for behaviour <- behaviours, behaviour not in [Protocol, Exception] do
      "`#{Ast.Module.name(behaviour)}`"
    end
  end

  defp entry_content(%Docs.Entry{kind: kind} = entry) do
    entry_header = entry |> entry_header() |> String.trim() |> Markdown.code_block()

    defs_header =
      cond do
        kind == :type -> "Definition"
        Enum.count_until(entry.defs, 2) > 1 -> "Specs"
        true -> "Spec"
      end

    defs =
      entry
      |> entry_defs()
      |> String.trim()
      |> Markdown.code_block()
      |> Markdown.section(header: defs_header, header_level: 1)

    docs =
      entry.doc
      |> entry_doc_content()
      |> Markdown.section(header: "Documentation", header_level: 1)

    [
      entry_header,
      entry_metadata(entry),
      defs,
      docs
    ]
    |> Markdown.join_sections(Markdown.separator())
  end

  defp attribute_content(attribute) do
    header = attribute |> String.trim() |> Markdown.code_block()

    [header, "**Kind:** _module attribute_"] |> Markdown.join_sections(Markdown.separator())
  end

  defp reserved_attribute?(attribute_name) do
    Module.reserved_attributes() |> Map.has_key?(attribute_name)
  end

  defp module_attribute_definition_text(%Project{} = project, module, attribute_name) do
    case Store.exact(project, "@#{attribute_name}", type: :module_attribute, subtype: :definition) do
      {:ok, []} ->
        {:error, :no_definition}

      [] ->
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

  defp entry_header(%Docs.Entry{} = entry) do
    signature = entry_signature(entry)
    module_name = Ast.Module.name(entry.module)

    case {module_name, last_module_name(module_name)} do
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

  defp entry_signature(%Docs.Entry{kind: kind} = entry) do
    case {entry.signature, kind} do
      {[signature | _], _kind} ->
        signature

      {_signature, :type} ->
        entry.defs
        |> List.first()
        |> String.split("::", parts: 2)
        |> List.first()
        |> String.split(" ", parts: 2)
        |> List.last()
        |> String.trim()
    end
  end

  defp last_module_name(module_name) do
    module_name
    |> String.split(".")
    |> List.last()
  end

  defp entry_metadata(%Docs.Entry{metadata: metadata} = entry) do
    kind =
      [entry_kind(entry), entry_doc_since(metadata)]
      |> Markdown.join_sections(" ")

    Markdown.join_sections([kind, entry_doc_deprecated(entry)])
  end

  defp entry_kind(%Docs.Entry{kind: kind, metadata: metadata}) do
    kind = if metadata[:guard], do: "guard", else: kind
    "**Kind:** _#{kind}_"
  end

  defp entry_doc_content(s) when is_binary(s), do: String.trim(s)
  defp entry_doc_content(_), do: nil

  defp entry_doc_since(%{since: nil}), do: ""
  defp entry_doc_since(%{since: ""}), do: ""
  defp entry_doc_since(%{since: version}), do: "(_since_ `#{version}`)"
  defp entry_doc_since(_medatada), do: ""

  defp entry_doc_deprecated(%Docs.Entry{kind: kind, metadata: metadata}) do
    cond do
      metadata[:deprecated] && metadata[:guard] ->
        "**This guard is deprecated. #{metadata[:deprecated]}.**"

      metadata[:deprecated] ->
        "**This #{kind} is deprecated. #{metadata[:deprecated]}.**"

      true ->
        ""
    end
  end

  defp entry_defs(%Docs.Entry{kind: :type, metadata: %{opaque: true}} = entry) do
    Enum.map_join(entry.defs, "\n", fn def ->
      def
      |> String.split("::", parts: 2)
      |> List.first()
      |> String.trim()
    end)
  end

  defp entry_defs(%Docs.Entry{kind: :type} = entry) do
    Enum.join(entry.defs, "\n")
  end

  defp entry_defs(%Docs.Entry{kind: kind} = entry)
       when kind in [:function, :macro] do
    Enum.map_join(entry.defs, "\n", &("@spec " <> &1))
  end

  defp entry_defs(%Docs.Entry{kind: :callback} = entry) do
    Enum.map_join(entry.defs, "\n", &("@callback " <> &1))
  end

  defp entry_defs(%Docs.Entry{kind: :macrocallback} = entry) do
    Enum.map_join(entry.defs, "\n", &("@macrocallback " <> &1))
  end

  defp sort_entries(entries) do
    Enum.sort_by(entries, &{&1.name, &1.arity})
  end
end
