defmodule Expert.Integrations.SemanticMetadata.CursorScope do
  @moduledoc false

  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.Document
  alias Forge.Document.Position

  @elixir_language_ids ["elixir", "elixir-script"]
  @blocks Map.new(~w(do else after rescue catch)a, &{Atom.to_string(&1), &1})
  @heredoc_delimiters ["\"\"\"", "'''"]
  @closing_delimiters %{"(" => ")", "[" => "]", "{" => "}", "<" => ">"}

  @type t :: %__MODULE__{
          argument: Macro.t() | nil,
          arguments: [Macro.t()],
          call: Macro.t() | nil,
          cursor_env: map() | nil,
          data: keyword(),
          document: map() | nil,
          entries: [map()],
          id: term(),
          sigil: map() | nil,
          target: mfa() | nil
        }

  defstruct [
    :argument,
    :call,
    :cursor_env,
    :document,
    :id,
    :sigil,
    :target,
    arguments: [],
    data: [],
    entries: []
  ]

  # The innermost context applies, with the scopes of every document that has it.
  # In Elixir that is a sigil or a call, and the language context covers the code
  # outside of them.
  def at(%Env{document: %{language_id: language_id}} = env, cursor_path, documents)
      when language_id in @elixir_language_ids do
    with :error <- code_scopes(documents, cursor_path, env), do: language_scopes(documents, env)
  end

  def at(%Env{} = env, cursor_path, documents) do
    with :error <- language_scopes(documents, env), do: code_scopes(documents, cursor_path, env)
  end

  # Several documents can have the same entry, so we keep the first one with docs.
  def entries(scopes) do
    entries = Enum.flat_map(scopes, & &1.entries)

    documented =
      for %{doc: _doc} = entry <- Enum.reverse(entries), into: %{}, do: {entry_key(entry), entry}

    entries
    |> Enum.uniq_by(&entry_key/1)
    |> Enum.map(&Map.get(documented, entry_key(&1), &1))
  end

  defp entry_key(entry), do: Map.take(entry, [:kind, :mfa, :name, :value])

  def existing_keywords([%__MODULE__{argument: argument} | _]) when argument != nil do
    with {:ok, path} <- Ast.keyword_path_at_cursor(argument),
         keywords when is_list(keywords) <- cursor_keywords(argument, path) do
      for {key, _value} <- keywords, name = Ast.keyword_key(key), name != nil, do: name
    else
      _ -> []
    end
  end

  def existing_keywords(_scopes), do: []

  def call_names(cursor_path) do
    for %{call: {form, _, _}} <- call_descriptors(cursor_path), uniq: true, do: call_name(form)
  end

  defp language_scopes(documents, %Env{} = env) do
    language_id = env.document.language_id

    case find_contexts(documents, &match?(%{language_id: ^language_id}, &1)) do
      [] -> :error
      contexts -> {:ok, enter_all(%__MODULE__{}, contexts)}
    end
  end

  defp code_scopes(documents, cursor_path, env) do
    with :error <- sigil_scopes(documents, cursor_path, env),
         do: call_scopes(documents, cursor_path, env)
  end

  defp sigil_scopes(documents, cursor_path, %Env{} = env) do
    with [_ | _] <- find_contexts(documents, &is_map_key(&1, :sigil)),
         {:ok, sigil} <- sigil_at(env.analysis, env.position, cursor_path),
         [_ | _] = contexts <- find_contexts(documents, &(&1[:sigil] == sigil.name)) do
      cursor_env = EngineApi.cursor_env(env.project, env.document, env.position)
      {:ok, enter_all(%__MODULE__{sigil: sigil, cursor_env: cursor_env}, contexts)}
    else
      _ -> :error
    end
  end

  defp call_scopes(documents, cursor_path, %Env{} = env) do
    contexts =
      for {key, document} <- documents,
          %{mfa: _mfa} = context <- document.contexts,
          do: {key, document, context}

    # The documents of the module that defines the function go first.
    contexts =
      Enum.sort_by(contexts, fn {key, _document, %{mfa: {module, _name, _arity}}} ->
        not String.starts_with?(key, "#{module}/")
      end)

    candidates =
      for %{call: {form, _, _}} = descriptor <- call_descriptors(cursor_path),
          name = call_name(form),
          matches =
            for(
              {_key, document, %{mfa: {_module, ^name, _arity}} = context} <- contexts,
              context_position(context) in [descriptor.position, {:argument, descriptor.index}],
              do: {document, context}
            ),
          matches != [],
          do: {descriptor, matches}

    case candidates do
      [_ | _] ->
        cursor_env = EngineApi.cursor_env(env.project, env.document, env.position)
        arities = call_arities(env.analysis.ast)

        scopes =
          for {descriptor, matches} <- candidates,
              descriptor = Map.put(descriptor, :arity, call_arity(descriptor, arities)),
              reduce: [] do
            scopes -> apply_call_contexts(scopes, descriptor, matches, cursor_env, env)
          end

        if scopes == [], do: :error, else: {:ok, scopes}

      _ ->
        :error
    end
  end

  defp find_contexts(documents, fun) do
    for {_key, document} <- documents,
        context <- Enum.filter(document.contexts, fun),
        do: {document, context}
  end

  defp apply_call_contexts(scopes, descriptor, matches, cursor_env, env) do
    entries = Enum.flat_map(scopes, & &1.entries)

    scope = %__MODULE__{
      arguments: descriptor.arguments,
      call: descriptor.container,
      cursor_env: cursor_env
    }

    matches
    |> Enum.filter(fn {_document, context} ->
      target?(descriptor, context.mfa, entries, cursor_env, env)
    end)
    |> Enum.split_with(fn {_document, context} -> is_map_key(context, :block) end)
    |> case do
      {[], []} ->
        scopes

      {[], contexts} ->
        %{scope | argument: descriptor.argument}
        |> enter_all(contexts)
        |> Enum.flat_map(&follow_value_scopes/1)

      # Blocks are inside the last argument, so their contexts are the innermost.
      {contexts, _arguments} ->
        enter_all(scope, contexts)
    end
  end

  defp enter_all(scope, contexts) do
    for {document, context} <- contexts,
        do: enter(%{scope | target: context[:mfa]}, document, context)
  end

  defp enter(%__MODULE__{} = scope, document, %{scope: id}) do
    %{entries: entries} = selected = Map.fetch!(document.scopes, id)
    %{scope | document: document, id: id, entries: entries, data: Map.get(selected, :data, [])}
  end

  defp follow_value_scopes(scope) do
    case Ast.keyword_path_at_cursor(scope.argument) do
      {:ok, path} -> Enum.reduce_while(path, [scope], &follow_keyword/2)
      :error -> [scope]
    end
  end

  defp follow_keyword(key, [scope]) do
    case Enum.find(scope.entries, &(&1.kind == :keyword and Atom.to_string(&1.name) == key)) do
      %{value_scope: id} -> {:cont, [enter(scope, scope.document, %{scope: id})]}
      _entry -> {:halt, []}
    end
  end

  defp call_descriptors(cursor_path) do
    path = Enum.reverse(cursor_path)

    for {parent, node} <- Enum.zip([nil | path], path),
        {:ok, arguments} <- [call_arguments(node)],
        {container, arguments} = piped(parent, node, arguments),
        {:ok, position, index, argument} <- [cursor_position(arguments)] do
      %{
        call: node,
        container: container,
        arguments: arguments,
        position: position,
        index: index,
        argument: argument
      }
    end
  end

  defp call_arguments({{:., _, [_module, name]}, _, arguments})
       when is_atom(name) and is_list(arguments),
       do: {:ok, arguments}

  defp call_arguments({name, _, arguments})
       when is_atom(name) and is_list(arguments),
       do: {:ok, arguments}

  defp call_arguments(_node), do: :error

  defp piped({:|>, _, [left, node]} = pipe, node, arguments), do: {pipe, [left | arguments]}
  defp piped(_parent, node, arguments), do: {node, arguments}

  defp cursor_position(arguments) do
    with {:ok, index, argument} <- Ast.cursor_argument(arguments) do
      case Ast.keyword_path_at_cursor(argument) do
        {:ok, [block | _]} when is_map_key(@blocks, block) ->
          {:ok, {:block, Map.fetch!(@blocks, block)}, index, argument}

        _path ->
          {:ok, {:argument, index}, index, argument}
      end
    end
  end

  # The cursor path stops at the cursor, so we count the arguments of its calls
  # in the AST of the document.
  defp call_arities(nil), do: %{}

  defp call_arities(ast) do
    ast
    |> Macro.prewalker()
    |> Enum.reduce(%{}, fn
      {form, meta, arguments}, arities when is_list(meta) and is_list(arguments) ->
        Map.put(arities, {{meta[:line], meta[:column]}, call_name(form)}, length(arguments))

      _node, arities ->
        arities
    end)
  end

  defp call_arity(
         %{call: {form, meta, _}, container: container, arguments: arguments} = descriptor,
         arities
       ) do
    piped = if container == descriptor.call, do: 0, else: 1

    case Map.fetch(arities, {{meta[:line], meta[:column]}, call_name(form)}) do
      {:ok, count} -> max(count + piped, length(arguments))
      :error -> length(arguments)
    end
  end

  defp call_name({:., _, [_module, name]}), do: name
  defp call_name(name), do: name

  defp target?(descriptor, {_module, _name, arity} = mfa, entries, cursor_env, env) do
    descriptor.arity == arity and
      (target_identity?(descriptor.call, mfa, cursor_env, env) or
         call_entry?(descriptor.call, mfa, entries))
  end

  defp target_identity?(
         {{:., _, [module_ast, name]}, _, _arguments},
         {module, name, _arity},
         cursor_env,
         env
       ),
       do: expand_module(module_ast, cursor_env, env) == {:ok, module}

  defp target_identity?({name, _, arguments}, {_, name, _} = mfa, cursor_env, env)
       when is_list(arguments),
       do: local_target?(mfa, cursor_env, env)

  defp target_identity?(_call, _mfa, _cursor_env, _env), do: false

  # Macros read the calls in their arguments, so `coalesce/2` in
  # `from(User, where: coalesce(name, |))` needs no import.
  defp call_entry?({name, _, arguments}, {_module, name, _arity} = mfa, entries)
       when is_list(arguments),
       do: Enum.any?(entries, &match?(%{mfa: ^mfa}, &1))

  defp call_entry?(_call, _mfa, _entries), do: false

  defp local_target?({module, name, arity} = mfa, cursor_env, %Env{} = env) do
    module_exports = &ModuleRegistry.module_exports(env.project, &1)

    {module, Atom.to_string(name), arity} in cursor_imports(cursor_env) or
      Analyzer.resolve_local_call(env.analysis, env.position, name, arity, module_exports) == mfa
  end

  defp cursor_imports(%{imports: imports}), do: imports
  defp cursor_imports(nil), do: []

  defp expand_module({:__aliases__, _, [first | rest]}, %{aliases: aliases}, _env)
       when is_map_key(aliases, [first]),
       do: {:ok, Module.concat([Map.fetch!(aliases, [first]) | rest])}

  defp expand_module(quoted, _cursor_env, env),
    do: Analyzer.expand_module(quoted, env.analysis, env.position)

  # In `where: na|` the value of the last key is an expression, so we read the
  # list that holds the key.
  defp cursor_keywords(argument, path) do
    case keywords_at(argument, path) do
      keywords when is_list(keywords) -> keywords
      _value -> keywords_at(argument, Enum.drop(path, -1))
    end
  end

  defp keywords_at({:__block__, _, [value]}, path), do: keywords_at(value, path)
  defp keywords_at(value, []), do: value

  defp keywords_at(keywords, [key | path]) when is_list(keywords) do
    Enum.find_value(keywords, fn
      {candidate, value} -> if Ast.keyword_key(candidate) == key, do: keywords_at(value, path)
      _value -> nil
    end)
  end

  defp keywords_at(_value, _path), do: nil

  defp context_position(%{argument: argument}), do: {:argument, argument}
  defp context_position(%{block: block}), do: {:block, block}

  defp sigil_at(%Analysis{} = analysis, %Position{} = position, cursor_path) do
    %{line: line, character: character} = Positions.cursor(analysis.document, position)
    cursor = {line, character}
    lines = analysis.document |> Document.to_string() |> String.split(["\r\n", "\n"])

    # The cursor path has a sigil only when the cursor is in its interpolation,
    # which holds Elixir code.
    interpolated =
      for {name, meta, [{:<<>>, _, _}, _]} <- cursor_path, do: {name, meta[:line], meta[:column]}

    analysis
    |> sigil_asts()
    |> Stream.flat_map(&Macro.prewalker/1)
    |> Stream.reject(fn
      {name, meta, _} when is_list(meta) -> {name, meta[:line], meta[:column]} in interpolated
      _node -> false
    end)
    |> Stream.map(&sigil(&1, lines))
    |> Enum.find(&(&1 != nil and within?(cursor, &1.content)))
    |> case do
      nil -> :error
      sigil -> {:ok, sigil}
    end
  end

  # The AST stops at the cursor while the document does not parse, so we read
  # the sigils that close after it from the recovered AST.
  defp sigil_asts(%Analysis{ast: ast, document: document}) do
    with true <- ast == nil or Ast.contains_cursor?(ast),
         {:error, recovered, _error, _comments} <- Ast.from(document) do
      [ast, recovered]
    else
      _ -> [ast]
    end
  end

  defp sigil({name, meta, [{:<<>>, _, parts}, modifiers]}, lines)
       when is_atom(name) and is_list(meta) and is_list(modifiers) do
    with "sigil_" <> sigil_name <- Atom.to_string(name),
         delimiter when is_binary(delimiter) <- meta[:delimiter],
         {line, column} when is_integer(line) and is_integer(column) <-
           {meta[:line], meta[:column]},
         opening_end = column + String.length("~" <> sigil_name <> delimiter),
         {:ok, content_start, {end_line, end_column} = content_end} <-
           sigil_content(lines, {line, opening_end}, delimiter, parts) do
      closing = Map.get(@closing_delimiters, delimiter, delimiter)
      sigil_end = {end_line, end_column + String.length(closing) + length(modifiers)}

      %{
        name: sigil_name,
        range: range({line, column}, sigil_end),
        content: range(content_start, content_end)
      }
    else
      _ -> nil
    end
  end

  defp sigil(_node, _lines), do: nil

  defp sigil_content(lines, {line, _column}, delimiter, _parts)
       when delimiter in @heredoc_delimiters do
    lines
    |> Enum.drop(line)
    |> Enum.with_index(line + 1)
    |> Enum.find_value(:error, fn {text, closing_line} ->
      trimmed = String.trim_leading(text)

      if String.starts_with?(trimmed, delimiter) do
        indentation = String.length(text) - String.length(trimmed)
        {:ok, {line + 1, 1}, {closing_line, indentation + 1}}
      end
    end)
  end

  defp sigil_content(lines, start, delimiter, parts) do
    closing = Map.get(@closing_delimiters, delimiter, delimiter)

    interpolations =
      for {:"::", _, [{_to_string, meta, _}, _]} <- parts,
          stop = meta[:closing],
          into: %{},
          do: {{meta[:line], meta[:column]}, {stop[:line], stop[:column]}}

    lines
    |> characters(start)
    |> Enum.reduce_while(:content, fn
      _character, :escaped ->
        {:cont, :content}

      {position, _char}, {:interpolation, stop} ->
        {:cont, if(position == stop, do: :content, else: {:interpolation, stop})}

      {position, char}, :content ->
        cond do
          stop = interpolations[position] -> {:cont, {:interpolation, stop}}
          char == "\\" -> {:cont, :escaped}
          char == closing -> {:halt, {:ok, start, position}}
          true -> {:cont, :content}
        end
    end)
    |> case do
      {:ok, _start, _stop} = content -> content
      _unclosed -> :error
    end
  end

  defp characters(lines, {line, column}) do
    lines
    |> Stream.drop(line - 1)
    |> Stream.with_index(line)
    |> Stream.flat_map(fn {text, current} ->
      from = if current == line, do: column, else: 1

      text
      |> String.codepoints()
      |> Enum.drop(from - 1)
      |> Enum.with_index(from)
      |> Enum.map(fn {char, char_column} -> {{current, char_column}, char} end)
    end)
  end

  defp within?(cursor, %{start: start, end: stop}) do
    cursor >= {start.line, start.character} and cursor <= {stop.line, stop.character}
  end

  defp range({start_line, start_character}, {end_line, end_character}) do
    %{
      start: %{line: start_line, character: start_character},
      end: %{line: end_line, character: end_character}
    }
  end
end
