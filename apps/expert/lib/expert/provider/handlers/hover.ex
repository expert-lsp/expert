defmodule Expert.Provider.Handlers.Hover do
  @behaviour Expert.Provider.Handler

  alias Expert.CodeIntelligence.Hex
  alias Expert.CodeIntelligence.References
  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Integrations
  alias Expert.Search.Store
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.CodeIntelligence.Docs
  alias Forge.CodeIntelligence.ModuleAttribute
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Markdown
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

  defp hover_content({:module, module}, %Project{} = project) do
    case EngineApi.docs(project, module, exclude_hidden: false) do
      {:ok, %Docs{} = module_docs} -> {:ok, Markdown.Module.content(module_docs)}
      _ -> {:error, :not_found}
    end
  end

  defp hover_content({:struct, module}, %Project{} = project) do
    case EngineApi.docs(project, module, exclude_hidden: false) do
      {:ok, %Docs{} = module_docs} -> {:ok, Markdown.Struct.content(module_docs)}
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
        |> Enum.map(&Markdown.Entry.content/1)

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
        |> Enum.map(&Markdown.Entry.content/1)

      {:ok, Markdown.join_sections(sections, Markdown.separator())}
    end
  end

  defp hover_content({:module_attribute, module, attribute_name}, %Project{} = project) do
    with false <- reserved_attribute?(attribute_name),
         {:ok, definition_text} <-
           module_attribute_definition_text(project, module, attribute_name) do
      module_attribute = ModuleAttribute.from_use(definition_text)

      {:ok, Markdown.ModuleAttribute.content(module_attribute)}
    else
      true ->
        # Fall back to using ElixirSense for reserved attributes
        {:error, :reserved}

      {:error, _} ->
        # Fall back to just showing the attribute name
        module_attribute = ModuleAttribute.from_use("@#{attribute_name}")

        {:ok, Markdown.ModuleAttribute.content(module_attribute)}
    end
  end

  defp hover_content(type, _) do
    {:error, {:unsupported, type}}
  end

  defp resolve_call_target(project, module, fun, arity) do
    Store.resolve_mfa(project, module, fun, arity)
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
end
