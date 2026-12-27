defmodule Expert.Integrations.SemanticMetadata.Handlers do
  @moduledoc false

  alias Expert.EngineApi
  alias Expert.Integrations
  alias Expert.Integrations.SemanticMetadata.Completion
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Expert.Integrations.SemanticMetadata.CursorScope
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Integrations.SemanticMetadata.Source
  alias Expert.Search.Indexer.Analysis.Aliases
  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Subject
  alias Forge.Ast.Analysis.Alias
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias Forge.Document
  alias Forge.Document.Location
  alias Forge.Project

  require Logger

  @kinds Candidate.Generic.kinds()
  @timeout 10_000

  def complete(scopes, cursor_path, %Env{document: document, position: position} = env) do
    fields = %{context: cursor_context(env), hint: hint(env)}
    decoder = &completion(&1, document, position)

    scopes
    |> Enum.flat_map(&invoke_all(&1, :completion, cursor_path, env, fields, decoder))
    |> combine()
  end

  def combine(results) do
    case Enum.find(results, &match?(%Result{mode: :delegate}, &1)) do
      nil ->
        %Result{
          mode: if(Enum.any?(results, &(&1.mode == :override)), do: :override, else: :augment),
          candidates: Enum.flat_map(results, & &1.candidates),
          incomplete?: Enum.any?(results, & &1.incomplete?)
        }

      delegation ->
        delegation
    end
  end

  def hover(%{env: %{document: document}, range: range} = cursor) do
    cursor
    |> invoke_identifier(:hover, &hover(&1, document, range))
    |> Enum.concat()
  end

  def definition(cursor),
    do: cursor |> invoke_identifier(:definition, &locations/1) |> Enum.concat()

  def resolve(%{env: %{document: document}, range: range} = cursor) do
    cursor
    |> invoke_identifier(:resolve, &resolution(&1, document, range))
    |> Enum.find(:ignore, &(&1 != nil))
  end

  def signature_help(cursor) do
    for scope <- cursor.scopes,
        signatures <-
          invoke_all(scope, :signature_help, cursor.cursor_path, cursor.env, %{}, &signatures/1),
        signature <- signatures,
        do: signature
  end

  def document_handlers(document, facet), do: handlers(Map.get(document, :handlers, []), facet)

  def references(handlers, %Project{} = project, entity, files) do
    request = %{entity: entity, files: files}
    call = &EngineApi.call_handler(project, &1, request)

    handlers
    |> call_all(:references, call, &locations/1)
    |> Enum.concat()
  end

  defp invoke_identifier(%{env: env} = cursor, facet, decoder) do
    range = if cursor.range, do: Positions.range(env.document, cursor.range)
    fields = %{identifier: cursor.identifier, range: range}
    Enum.flat_map(cursor.scopes, &invoke_all(&1, facet, cursor.cursor_path, env, fields, decoder))
  end

  defp invoke_all(%CursorScope{} = scope, facet, cursor_path, env, fields, decoder) do
    case handlers(scope.handlers, facet) do
      [] ->
        []

      handlers ->
        project = env.project
        request = Map.merge(request(scope, cursor_path, env), fields)
        call_all(handlers, facet, &call(scope.document, &1, project, request), decoder)
    end
  end

  defp handlers(handlers, facet) do
    facet = Atom.to_string(facet)
    for {^facet, handler} <- handlers, do: handler
  end

  defp request(%CursorScope{} = scope, cursor_path, %Env{} = env) do
    %{aliases: aliases, imports: imports} = scope.cursor_env || analyzed_env(env)

    request = %{
      aliases: aliases,
      imports: imports,
      ancestors: cursor_path,
      call: %{args: scope.arguments, ast: scope.call, target: scope.target},
      language_id: env.document.language_id,
      module: if(env.position_module != "", do: env.position_module),
      path: env.document.path,
      position: Positions.cursor(env.document, env.position),
      semantic: %{scope: scope.id, target: scope.target},
      sigil: scope.sigil,
      source: Document.to_string(env.document),
      uri: env.document.uri
    }

    # A module can compile a file of another language, so the language scope of a document
    # gets the environments its file is compiled in.
    if scope.sigil == nil and scope.target == nil,
      do: Map.put(request, :environments, Source.environments(env.project, env.document.path)),
      else: request
  end

  defp analyzed_env(%Env{analysis: analysis, position: position, project: project}) do
    {aliases, _line} = in_scope = Aliases.in_scope(analysis, position)

    %{
      aliases:
        for(
          %Alias{as: as} <- aliases,
          {:ok, module} <- [Aliases.fetch(in_scope, as)],
          into: %{},
          do: {as, module}
        ),
      imports:
        Analyzer.imports_at(analysis, position, &ModuleRegistry.module_exports(project, &1))
    }
  end

  defp hint(%Env{} = env) do
    if Env.in_context?(env, :string) do
      case Regex.run(~r/[[:alnum:]_!?.\/:-]+$/u, env.prefix) do
        [hint] -> hint
        nil -> ""
      end
    else
      Completion.hint(env)
    end
  end

  defp cursor_context(%Env{} = env) do
    if Env.in_context?(env, :string), do: :string, else: :code
  end

  # The engine doesn't load Expert's modules, so we run Expert's own handlers here.
  defp call(document, {module, function} = handler, project, request) do
    if document in Integrations.documents(),
      do: apply(module, function, [request]),
      else: EngineApi.call_handler(project, handler, request)
  end

  defp call_all(handlers, facet, call, decoder) do
    :expert_task_queue
    |> Task.Supervisor.async_stream_nolink(handlers, &(&1 |> call.() |> decoder.()),
      max_concurrency: 1,
      timeout: @timeout,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.flat_map(fn
      {:ok, result} ->
        [result]

      {:exit, {{module, function}, _reason}} ->
        Logger.warning("Handler #{facet} failed handler=#{Subject.module(module)}.#{function}")
        []
    end)
  end

  defp completion(items, document, cursor) when is_list(items),
    do: %Result{mode: :augment, candidates: items(items, document, cursor), incomplete?: true}

  defp completion(%{delegate: %{source: source}}, _document, _cursor) when is_binary(source),
    do: %Result{mode: :delegate, delegate: source}

  defp completion(%{items: items} = response, document, cursor) do
    %Result{
      mode: completion_mode(Map.get(response, :mode, :augment)),
      candidates: items(items, document, cursor),
      incomplete?: boolean(Map.get(response, :incomplete?, true))
    }
  end

  defp items(items, document, cursor) when is_list(items),
    do: Enum.map(items, &item(&1, document, cursor))

  defp item(%{insert_text: _text, snippet: _snippet}, _document, _cursor),
    do: raise(ArgumentError, "an item has both :insert_text and :snippet")

  defp item(%{label: label, kind: kind} = item, document, cursor)
       when is_binary(label) and kind in @kinds do
    %Candidate.Generic{
      label: label,
      kind: kind,
      range: Positions.completion_range(document, cursor, Map.get(item, :range)),
      filter_text: text(item, :filter_text) || label,
      insert_text: text(item, :insert_text),
      snippet: text(item, :snippet),
      detail: text(item, :detail),
      documentation: text(item, :documentation)
    }
  end

  defp completion_mode(mode) when mode in [:augment, :override], do: mode

  defp boolean(value) when is_boolean(value), do: value

  defp hover(nil, _document, _range), do: []
  defp hover("", _document, _range), do: []
  defp hover(markdown, _document, range) when is_binary(markdown), do: [{markdown, range}]

  defp hover(%{contents: markdown, range: range}, document, _range) when is_binary(markdown),
    do: [{markdown, Positions.to_range(document, range)}]

  defp hover(%{contents: markdown}, _document, range) when is_binary(markdown),
    do: [{markdown, range}]

  defp locations(locations) when is_list(locations) do
    Enum.map(locations, fn %{path: path, range: range} when is_binary(path) ->
      uri = Document.Path.ensure_uri(path)
      {:ok, document} = Document.Store.open_temporary(uri)
      Location.new(Positions.to_range(document, range), uri)
    end)
  end

  defp resolution(nil, _document, _identifier_range), do: nil

  defp resolution(%{delegate: %{source: source}}, _document, _identifier_range)
       when is_binary(source),
       do: {:delegate, source}

  defp resolution(%{entity: entity} = response, document, identifier_range) do
    range =
      case response do
        %{range: range} -> Positions.to_range(document, range)
        %{} -> identifier_range
      end

    {:entity, entity(entity), range}
  end

  defp entity(%{kind: kind, module: module} = entity)
       when kind in [:module, :struct] and is_atom(module) and map_size(entity) == 2,
       do: {kind, module}

  defp entity(%{kind: kind, module: module, name: name, arity: arity} = entity)
       when kind in [:function, :macro, :type] and is_atom(module) and is_atom(name) and
              is_integer(arity) and arity >= 0 and map_size(entity) == 4,
       do: {if(kind == :type, do: :type, else: :call), module, name, arity}

  defp signatures(signatures) when is_list(signatures), do: Enum.map(signatures, &signature/1)

  defp signature(%{label: label} = signature) when is_binary(label) do
    parameters =
      Enum.map(Map.get(signature, :parameters, []), fn parameter when is_binary(parameter) ->
        parameter
      end)

    %{
      label: label,
      parameters: parameters,
      doc: text(signature, :doc),
      active_parameter: active_parameter(Map.get(signature, :active_parameter), parameters)
    }
  end

  defp active_parameter(nil, _parameters), do: nil

  defp active_parameter(index, parameters)
       when is_integer(index) and index >= 0 and index < length(parameters),
       do: index

  defp text(map, key) do
    case Map.get(map, key) do
      nil -> nil
      text when is_binary(text) -> text
    end
  end
end
