defmodule Engine.Completion.Context do
  @moduledoc """
  The expanded document at the cursor, and what its modules define.
  """

  alias Engine.Module.Loader
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env

  defstruct [:env, :source, :cursor_env, :modules, :piped, :access_keys]

  @empty_cursor_env %{
    module: nil,
    function: nil,
    aliases: %{},
    imports: [],
    variables: [],
    attributes: [],
    behaviours: []
  }

  @doc """
  Returns the functions and macros of a module in the document with their argument names.

  Functions defined by a macro have no head in the code, so they have no argument names.
  """
  def definitions(%{source: source} = context, module) do
    heads = written_heads(module_expressions(context, module))

    # The name in `def unquote(name)()` is only known when the module is compiled
    for {kind, defined} <- [function: source.functions, macro: source.macros],
        {name, arity} = definition <- Map.get(defined, module, []),
        name != :unquote,
        into: %{} do
      {define, argument_names} = Map.get(heads, definition, {nil, nil})
      {{name, arity}, {kind, define, argument_names}}
    end
  end

  # Later entries replace earlier ones, so the first clause must come last
  defp written_heads(expressions) do
    for {define, _, [head | _]} <- Enum.reverse(expressions),
        {name, _, parameters} <- [without_guard(head)],
        parameters = if(is_list(parameters), do: parameters, else: []),
        arity <- arities(parameters),
        into: %{},
        do: {{name, arity}, {define, Ast.parameter_names(parameters, arity)}}
  end

  defp without_guard({:when, _, [head | _guards]}), do: head
  defp without_guard(head), do: head

  defp arities(parameters) do
    arity = length(parameters)
    (arity - Enum.count(parameters, &match?({:\\, _, _}, &1)))..arity
  end

  @doc """
  Expands the document at the cursor of `env`.
  """
  def new(%Env{} = env) do
    source = Analysis.expand_at(env.document, env.position)

    %__MODULE__{
      env: env,
      source: source,
      cursor_env: source.cursor_env || @empty_cursor_env,
      modules: Map.new(written_modules(source.document, nil))
    }
  end

  # Returns the code of each module in the document, without nested modules
  defp written_modules(code, parent) do
    {_code, modules} =
      Macro.prewalk(code, [], fn
        {:defmodule, _, [{:__aliases__, _, [first | _] = segments}, [{_do, body}]]}, modules
        when is_atom(first) ->
          module = Module.concat(List.wrap(parent) ++ segments)
          {nil, [{module, without_modules(body)} | written_modules(body, module)] ++ modules}

        node, modules ->
          {node, modules}
      end)

    modules
  end

  defp without_modules(body) do
    Macro.prewalk(body, fn
      {:defmodule, _, _} -> nil
      node -> node
    end)
  end

  @doc """
  Returns the behaviours of a module.

  The compiled module also has the behaviours set after the cursor.
  """
  def behaviours(%{cursor_env: %{module: nil}}, _module), do: []

  def behaviours(%{cursor_env: %{module: module, behaviours: behaviours}}, module),
    do: Enum.uniq(behaviours ++ compiled_behaviours(module))

  def behaviours(_context, module), do: compiled_behaviours(module)

  @doc """
  Returns the behaviours of a compiled module.
  """
  def compiled_behaviours(module) do
    attributes = if loaded?(module), do: module.module_info(:attributes), else: []
    for {:behaviour, behaviours} <- attributes, behaviour <- behaviours, do: behaviour
  end

  @doc """
  Returns the module named by a quoted alias, `__MODULE__` or atom.
  """
  def written_module(context, {:__MODULE__, _, _}),
    do: current_module(context, [])

  def written_module(context, {:__aliases__, _, [{:__MODULE__, _, _} | segments]}),
    do: current_module(context, segments)

  def written_module(context, {:__aliases__, _, [first | _] = segments}) when is_atom(first),
    do: {:ok, expand_alias(context, Enum.map(segments, &to_string/1))}

  def written_module(_context, module) when is_atom(module) and module not in [nil, true, false],
    do: {:ok, module}

  def written_module(_context, _quoted), do: :error

  @doc """
  Returns the top-level expressions of a module in the document.
  """
  def module_expressions(context, module), do: expressions(context.modules[module])

  defp expressions({:__block__, _, expressions}), do: expressions
  defp expressions(nil), do: []
  defp expressions(expression), do: [expression]

  @doc """
  Returns the module at the cursor with the segments of `rest` appended.
  """
  def current_module(%{cursor_env: %{module: nil}}, _rest), do: :error

  def current_module(%{cursor_env: %{module: module}}, rest),
    do: {:ok, Module.concat([module | rest])}

  @doc """
  Expands the first segment with the aliases at the cursor.
  """
  def expand_alias(context, [first | rest] = segments) do
    Enum.find_value(context.cursor_env.aliases, Module.concat(segments), fn {as, module} ->
      if Enum.map(as, &Atom.to_string/1) == [first], do: Module.concat([module | rest])
    end)
  end

  @doc """
  Returns the module named by the path of a cursor context.
  """
  def typed_module({:alias, typed}, context),
    do: {:ok, expand_alias(context, typed |> List.to_string() |> String.split("."))}

  def typed_module({:alias, {:local_or_var, ~c"__MODULE__"}, typed}, context),
    do: current_module(context, typed |> List.to_string() |> String.split("."))

  def typed_module({:var, ~c"__MODULE__"}, context), do: current_module(context, [])
  def typed_module({:unquoted_atom, typed}, _context), do: {:ok, List.to_atom(typed)}
  def typed_module(_path, _context), do: :error

  @doc """
  Returns the struct fields of a module, from the document or the compiled module.
  """
  def field_names(context, module) do
    written =
      for {define, _, [fields]} when define in [:defstruct, :defexception] <-
            module_expressions(context, module),
          is_list(fields),
          field <- if(define == :defexception, do: [:__exception__ | fields], else: fields),
          name = if(is_tuple(field), do: elem(field, 0), else: field),
          is_atom(name),
          do: name

    cond do
      written != [] ->
        written

      Loader.ensure_loaded?(module) and function_exported?(module, :__struct__, 0) ->
        module.__struct__() |> Map.from_struct() |> Map.keys()

      true ->
        []
    end
  end

  @doc """
  Returns whether a module is compiled and loaded.
  """
  def loaded?(module),
    do: Loader.ensure_loaded?(module) and function_exported?(module, :module_info, 1)
end
