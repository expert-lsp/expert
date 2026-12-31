defmodule Engine.Completion.Shapes do
  @moduledoc """
  Infers the structs and maps that a value can be from the code before the cursor.
  """

  alias Engine.Completion.Context
  alias Forge.Ast

  @doc """
  Returns what `value` can be at the cursor: `{:struct, module, fields}`, `{:map, fields}`,
  `{:tuple, elements}`, `{:list, element}` or `{:atom, atom}`.
  """
  def of(context, value),
    do: shapes(context, {:value, value, bind(context, bindings(context), value, %{})})

  # Returns each pattern before the cursor with its value, nearest first:
  #
  #     def run(state) do
  #       {:ok, user} = fetch(state)
  #       |
  #
  # returns `{:ok, user}` with `fetch(state)`, then `run(state)` with no value
  defp bindings(%{cursor_env: %{function: function}, source: %{code: code}}) do
    path = Ast.cursor_path(code)
    path_bindings(if function, do: definition_path(path), else: path)
  end

  # The other definitions of a module have their own variables
  defp definition_path([
         node,
         {:__block__, _, _} = block,
         {:do, block},
         _blocks,
         {:defmodule, _, _} | _
       ]),
       do: [node]

  defp definition_path([node | path]), do: [node | definition_path(path)]
  defp definition_path([]), do: []

  defp path_bindings([_inside, {:->, _, [heads, _body]} | path]) do
    clause =
      case {heads, subject(path)} do
        {[head], {:ok, {_name, _, context} = variable}} when is_atom(context) ->
          pattern = with {:when, _, [pattern, _guard]} <- head, do: pattern
          checks(head) ++ [{pattern, {:value, variable}}, {variable, {:pattern, pattern}}]

        {[head], {:ok, subject}} ->
          checks(head) ++ [{head, {:value, subject}}]

        {_heads, :condition} ->
          Enum.flat_map(heads, &matches(&1, :value))

        {_heads, _subject} ->
          Enum.flat_map(heads, &(checks(&1) ++ [{&1, nil}]))
      end

    clause ++ path_bindings(path)
  end

  defp path_bindings([child, parent | path]) do
    earlier = parent |> children() |> Enum.take_while(&(&1 != child)) |> Enum.reverse()
    arrow = if match?({:for, _, _}, parent), do: :element, else: :value

    heads =
      if match?([{:do, _} | _], child) or match?({:when, _, _}, parent), do: earlier, else: []

    Enum.flat_map(earlier, &matches(&1, arrow)) ++
      Enum.flat_map(heads, &(checks(&1) ++ [{&1, nil}])) ++ path_bindings([parent | path])
  end

  defp path_bindings(_path), do: []

  defp subject([_clauses, {:do, _}, _blocks, {:case, _, [subject, _]} | _]), do: {:ok, subject}

  defp subject([_clauses, {:do, _}, _blocks, {:case, _, [_]}, {:|>, _, [subject, _]} | _]),
    do: {:ok, subject}

  defp subject([_clauses, {:do, _}, _blocks, {:cond, _, _} | _]), do: :condition
  defp subject(_path), do: :error

  defp checks({:when, _, arguments}), do: arguments |> List.last() |> matches(:value)
  defp checks(_head), do: []

  defp children({:->, _, _}), do: []
  defp children([{:do, _} | _]), do: []
  defp children({_name, _, arguments}) when is_list(arguments), do: arguments
  defp children(list) when is_list(list), do: list
  defp children(_quoted), do: []

  defp matches({:=, meta, [left, {:=, _, [right, value]}]}, arrow),
    do: matches({:=, meta, [{:=, meta, [left, right]}, value]}, arrow)

  defp matches({:=, _, [pattern, value]}, arrow),
    do: [{pattern, {:value, value}} | matches(value, arrow)]

  defp matches({:<-, _, [pattern, value]}, arrow),
    do: checks(pattern) ++ [{pattern, {arrow, value}} | matches(value, :value)]

  defp matches({check, _, [value, module]}, _arrow) when check in [:is_struct, :is_exception],
    do: known(value, {:%, [], [module, {:%{}, [], []}]})

  defp matches({:is_map_key, _, [value, key]}, _arrow) when is_atom(key),
    do: known(value, {:%{}, [], [{key, nil}]})

  defp matches({{:., _, [:erlang, :is_map_key]}, _, [key, value]}, _arrow) when is_atom(key),
    do: known(value, {:%{}, [], [{key, nil}]})

  defp matches({{:., _, [value, key]}, _, []} = field, arrow) when is_atom(key),
    do: known(field, nil) ++ matches(value, arrow)

  defp matches(quoted, _arrow),
    do: quoted |> children() |> Enum.reverse() |> Enum.flat_map(&matches(&1, :value))

  # `is_struct(user, User)` and `user.address.city` tell us the fields of `user`
  defp known({name, _, context} = variable, pattern) when is_atom(name) and is_atom(context),
    do: [{variable, {:known, pattern}}]

  defp known({{:., _, [value, key]}, _, []}, pattern) when is_atom(key),
    do: known(value, {:%{}, [], [{key, pattern}]})

  defp known(_value, _pattern), do: []

  # Nested values are read lazily because a type can contain itself
  defp shapes(context, {:value, quoted, variables}), do: value_shapes(quoted, context, variables)
  defp shapes(context, {:type, module, type, seen}), do: type_shapes(type, context, module, seen)
  defp shapes(context, {:one_of, values}), do: shapes_of(values, context)

  defp shapes(context, {:field, shape, name}),
    do: context |> field_values(shape, name) |> shapes_of(context)

  defp shapes(_context, shape), do: [shape]

  defp value_shapes({:%, _, [module, {:%{}, _, fields}]}, context, variables) do
    for {:struct, module, []} <- structs(context, [module]),
        do: {:struct, module, literal_fields(fields, &{:value, &1, variables})}
  end

  defp value_shapes({:%{}, _, [{:|, _, [updated, fields]}]}, context, variables) do
    fields = literal_fields(fields, &{:value, &1, variables})
    updated |> value_shapes(context, variables) |> put_fields(fields)
  end

  defp value_shapes({:%{}, _, fields}, _context, variables),
    do: [{:map, literal_fields(fields, &{:value, &1, variables})}]

  defp value_shapes({:=, _, [left, right]}, context, variables),
    do: value_shapes(right, context, variables) ++ value_shapes(left, context, variables)

  defp value_shapes({:__block__, _, [_ | _] = expressions}, context, variables) do
    [value | earlier] = Enum.reverse(expressions)
    bindings = Enum.flat_map(earlier, &matches(&1, :value))
    value_shapes(value, context, bind(context, bindings, value, variables))
  end

  # `case` and similar blocks return the value of one of their clauses
  defp value_shapes({construct, _, [_ | _] = arguments}, context, variables)
       when construct in [:case, :cond, :if, :unless, :with, :try, :receive] do
    {arguments, [blocks]} = Enum.split(arguments, -1)
    bindings = arguments |> Enum.reverse() |> Enum.flat_map(&matches(&1, :value))

    for {_block, body} <- if(Keyword.keyword?(blocks), do: blocks, else: []),
        {heads, value} <- clauses(body),
        bindings = clause_bindings(construct, arguments, heads) ++ bindings,
        shape <- value_shapes(value, context, bind(context, bindings, value, variables)),
        do: shape
  end

  defp value_shapes({:@, _, [{name, _, nil}]}, context, variables),
    do: context |> attribute_value(name) |> value_shapes(context, variables)

  defp value_shapes({:|>, _, [first, {name, meta, arguments}]}, context, variables),
    do: value_shapes({name, meta, [first | arguments || []]}, context, variables)

  defp value_shapes({{:., _, [left, name]}, _, arguments}, context, variables)
       when is_atom(name) do
    case Context.written_module(context, left) do
      {:ok, module} -> call_shapes(module, name, arguments, context, variables)
      :error -> context |> field_values({:value, left, variables}, name) |> shapes_of(context)
    end
  end

  defp value_shapes({:{}, _, _} = tuple, _context, variables),
    do: collection_shapes(tuple, &{:value, &1, variables})

  defp value_shapes({name, _, arguments}, context, variables)
       when is_atom(name) and is_list(arguments) do
    module = function_module(context, name, length(arguments))
    call_shapes(module, name, arguments, context, variables)
  end

  defp value_shapes({name, _, variable_context}, _context, variables)
       when is_atom(name) and is_atom(variable_context),
       do: Map.get(variables, name, [])

  defp value_shapes(quoted, _context, variables),
    do: collection_shapes(quoted, &{:value, &1, variables})

  defp clauses([{:->, _, _} | _] = clauses),
    do: for({:->, _, [heads, value]} <- clauses, do: {heads, value})

  defp clauses(value), do: [{[], value}]

  defp clause_bindings(:case, [subject], [head]), do: [{head, {:value, subject}}]
  defp clause_bindings(_construct, _arguments, heads), do: Enum.map(heads, &{&1, nil})

  defp call_shapes(module, name, arguments, context, _variables),
    do: returned(context, module, name, length(arguments))

  # An unknown value with these fields is a map
  defp put_fields([], fields), do: [{:map, fields}]

  defp put_fields(shapes, fields) do
    Enum.map(shapes, fn
      {:struct, module, known} -> {:struct, module, Keyword.merge(known, fields)}
      {:map, known} -> {:map, Keyword.merge(known, fields)}
      shape -> shape
    end)
  end

  defp type_shapes({:|, _, [left, right]}, context, module, seen),
    do: type_shapes(left, context, module, seen) ++ type_shapes(right, context, module, seen)

  defp type_shapes({:"::", _, [_name, type]}, context, module, seen),
    do: type_shapes(type, context, module, seen)

  defp type_shapes({:%, _, [struct, {:%{}, _, fields}]}, context, module, _seen) do
    for {:struct, struct, []} <- structs(context, [struct]),
        do: {:struct, struct, literal_fields(fields, &{:type, module, &1, []})}
  end

  defp type_shapes({:%{}, _, fields}, _context, module, _seen),
    do: [{:map, literal_fields(fields, &{:type, module, &1, []})}]

  defp type_shapes({list, _, [element]}, _context, module, _seen)
       when list in [:list, :nonempty_list],
       do: [{:list, {:type, module, element, []}}]

  defp type_shapes({{:., _, [remote, name]}, _, arguments}, context, _module, seen) do
    case Context.written_module(context, remote) do
      {:ok, remote} -> named_type_shapes(context, remote, name, length(arguments), seen)
      :error -> []
    end
  end

  defp type_shapes({name, _, arguments}, context, module, seen)
       when is_atom(name) and name != :{},
       do: named_type_shapes(context, module, name, length(List.wrap(arguments)), seen)

  defp type_shapes(type, _context, module, _seen),
    do: collection_shapes(type, &{:type, module, &1, []})

  defp collection_shapes({:{}, _, elements}, wrap), do: [{:tuple, Enum.map(elements, wrap)}]
  defp collection_shapes({left, right}, wrap), do: [{:tuple, [wrap.(left), wrap.(right)]}]
  defp collection_shapes([{:|, _, [first, _rest]} | _], wrap), do: [{:list, wrap.(first)}]
  defp collection_shapes([first | _], wrap), do: [{:list, wrap.(first)}]
  defp collection_shapes(atom, _wrap) when is_atom(atom), do: [{:atom, atom}]
  defp collection_shapes(_quoted, _wrap), do: []

  defp shapes_of(values, context), do: Enum.flat_map(values, &shapes(context, &1))

  defp literal_fields(fields, wrap) do
    for {key, value} <- fields,
        field = with({kind, _, [key]} when kind in [:required, :optional] <- key, do: key),
        is_atom(field) and field != :__struct__,
        do: {field, wrap.(value)}
  end

  defp named_type_shapes(context, module, name, arity, seen) do
    case {module, name, arity} not in seen && type_definition(context, module, name, arity) do
      {:ok, body} -> shapes(context, {:type, module, body, [{module, name, arity} | seen]})
      _unknown -> []
    end
  end

  defp returned(context, module, name, arity) do
    for {_arguments, type} <- specs(context, module, name, arity),
        shape <- shapes(context, {:type, module, type, []}),
        do: shape
  end

  defp function_module(%{cursor_env: cursor_env}, name, arity) do
    imported = {Atom.to_string(name), arity}

    Enum.find_value(cursor_env.imports, cursor_env.module, fn {module, name, arity} ->
      if {name, arity} == imported, do: module
    end)
  end

  defp field_values(context, value, name) when is_atom(name) do
    Enum.flat_map(shapes(context, value), fn
      {:struct, module, fields} ->
        case Keyword.fetch(fields, name) do
          {:ok, value} ->
            [value]

          :error ->
            for type <- List.wrap(field_types(context, module)[name]),
                do: {:type, module, type, []}
        end

      {:map, fields} ->
        Keyword.get_values(fields, name)

      _shape ->
        []
    end)
  end

  defp field_values(_context, _value, _name), do: []

  # Returns the shapes of the variables used in `value`, reading the bindings
  # in order
  defp bind(context, bindings, value, variables) do
    {bindings, _names} =
      Enum.reduce(bindings, {[], variable_names(value)}, fn {pattern, source} = binding,
                                                            {used, names} ->
        if Enum.any?(variable_names(pattern), &(&1 in names)),
          do: {[binding | used], variable_names(source) ++ names},
          else: {used, names}
      end)

    Enum.reduce(bindings, variables, fn
      {{name, _, _}, {:known, pattern}}, variables ->
        shapes = known_shapes(pattern, variables[name] || [], context, variables)
        Map.put(variables, name, shapes)

      {pattern, source}, variables ->
        for name <- variable_names(pattern),
            values = source_values(source, context, variables),
            matched = matched_values(pattern, name, values, context, variables),
            shapes = shapes_of(matched, context),
            # A match always rebinds the variable, even to an unknown value
            shapes != [] or match?({kind, _} when kind != :pattern, source),
            into: variables,
            do: {name, shapes}
    end)
  end

  defp known_shapes({:%{}, _, [{key, value}]}, shapes, _context, variables) do
    value = if value, do: {:value, value, variables}

    Enum.map(if(shapes == [], do: [{:map, []}], else: shapes), fn
      {:struct, _module, _fields} = shape when value == nil ->
        shape

      {kind, _fields} = shape when kind != :map ->
        shape

      shape ->
        values = Enum.reject([{:field, shape, key}, value], &is_nil/1)
        [shape] = put_fields([shape], [{key, {:one_of, values}}])
        shape
    end)
  end

  defp known_shapes(struct, shapes, context, variables),
    do: Enum.uniq(shapes ++ value_shapes(struct, context, variables))

  defp source_values(nil, _context, _variables), do: []

  defp source_values({:element, value}, context, variables) do
    for {:list, element} <- value_shapes(value, context, variables), do: element
  end

  defp source_values({_kind, value}, context, variables),
    do: value_shapes(value, context, variables)

  defp variable_names(quoted) do
    {_quoted, names} =
      Macro.prewalk(quoted, [], fn
        {name, _, context} = node, names when is_atom(name) and is_atom(context) ->
          {node, [name | names]}

        node, names ->
          {node, names}
      end)

    names
  end

  # Returns the values bound to the variable when the pattern matches `values`,
  # or `nil` if the variable is not in the pattern
  defp matched_values({name, _, variable_context}, name, values, _context, _variables)
       when is_atom(variable_context),
       do: values

  defp matched_values({:=, _, [left, right]}, name, values, context, variables) do
    matched_values(left, name, [{:value, right, variables} | values], context, variables) ||
      matched_values(right, name, [{:value, left, variables} | values], context, variables)
  end

  defp matched_values({:when, _, arguments}, name, values, context, variables) do
    arguments
    |> Enum.drop(-1)
    |> Enum.find_value(&matched_values(&1, name, values, context, variables))
  end

  defp matched_values({:%, _, [module, fields]}, name, values, context, variables),
    do: matched_values(fields, name, structs(context, [module]) ++ values, context, variables)

  defp matched_values({:in, _, [exception, modules]}, name, _values, context, variables) do
    structs = structs(context, List.wrap(modules))
    matched_values(exception, name, structs, context, variables)
  end

  defp matched_values({:%{}, _, fields}, name, values, context, variables) do
    Enum.find_value(fields, fn
      {key, field} when is_atom(key) ->
        values = Enum.flat_map(values, &field_values(context, &1, key))
        matched_values(field, name, values, context, variables)

      _field ->
        nil
    end)
  end

  defp matched_values({:{}, _, elements}, name, values, context, variables) do
    tuples = matching_tuples(elements, values, context)

    elements
    |> Enum.with_index()
    |> Enum.find_value(fn {element, index} ->
      matched_values(element, name, Enum.map(tuples, &Enum.at(&1, index)), context, variables)
    end)
  end

  defp matched_values({left, right}, name, values, context, variables),
    do: matched_values({:{}, [], [left, right]}, name, values, context, variables)

  defp matched_values({function, _, arguments}, name, _values, context, variables)
       when is_atom(function) and is_list(arguments) do
    arguments
    |> Enum.zip(argument_types(context, function, length(arguments)))
    |> Enum.find_value(fn {argument, types} ->
      matched_values(argument, name, types, context, variables)
    end)
  end

  defp matched_values([_ | _] = list, name, values, context, variables) do
    element = for {:list, element} <- shapes_of(values, context), do: element

    Enum.find_value(list, fn
      {:|, _, [first, rest]} ->
        matched_values(first, name, element, context, variables) ||
          matched_values(rest, name, values, context, variables)

      item ->
        matched_values(item, name, element, context, variables)
    end)
  end

  defp matched_values(_pattern, _name, _values, _context, _variables), do: nil

  defp structs(context, modules) do
    for module <- modules, {:ok, module} <- [Context.written_module(context, module)] do
      {:struct, module, []}
    end
  end

  # `{:ok, uri}` matches only the first type of `{:ok, URI.t()} | {:error, term()}`
  defp matching_tuples(elements, values, context) do
    for {:tuple, types} <- shapes_of(values, context),
        length(types) == length(elements),
        Enum.all?(Enum.zip(elements, types), fn {element, type} ->
          not is_atom(element) or {:atom, element} in shapes(context, type)
        end),
        do: types
  end

  # The arguments of the function around the cursor get the types of its spec
  defp argument_types(%{cursor_env: %{function: function, module: module}} = context, name, arity) do
    specs =
      if function == {Atom.to_string(name), arity},
        do: specs(context, module, name, arity),
        else: []

    for index <- 0..(arity - 1)//1 do
      for {arguments, _return} <- specs,
          length(arguments) == arity,
          do: {:type, module, Enum.at(arguments, index), []}
    end
  end

  defp attribute_value(context, name) do
    context
    |> Context.module_expressions(context.cursor_env.module)
    |> Enum.find_value(fn
      {:@, _, [{^name, _, [value]}]} -> value
      _expression -> nil
    end)
  end

  defp type_definition(context, module, name, arity) do
    written =
      for {:@, _, [{kind, _, [{:"::", _, [{^name, _, arguments}, body]}]}]} <-
            Context.module_expressions(context, module),
          kind in [:type, :typep, :opaque],
          length(List.wrap(arguments)) == arity,
          do: body

    compiled = fn ->
      with {:ok, types} <- Code.Typespec.fetch_types(module),
           {_kind, type} <-
             Enum.find(
               types,
               &match?({_, {^name, _, arguments}} when length(arguments) == arity, &1)
             ) do
        {:"::", _, [_name, body]} = Code.Typespec.type_to_quoted(type)
        {:ok, body}
      else
        _ -> :error
      end
    end

    if written == [], do: compiled.(), else: {:ok, hd(written)}
  end

  defp specs(context, module, name, arity) do
    written =
      for {:@, _, [{:spec, _, [spec]}]} <- Context.module_expressions(context, module), do: spec

    compiled =
      with false <- is_map_key(context.modules, module),
           {:ok, specs} <- Code.Typespec.fetch_specs(module) do
        for {{^name, _arity}, clauses} <- specs,
            clause <- clauses,
            do: Code.Typespec.spec_to_quoted(name, clause)
      else
        _ -> []
      end

    typed_heads(written ++ compiled, name, arity)
  end

  # A call that omits default arguments uses the spec of the full arity
  defp typed_heads(specs, name, arity) do
    heads =
      for spec <- specs,
          spec = with({:when, _, [spec, _guards]} <- spec, do: spec),
          {:"::", _, [{^name, _, arguments}, type]} <- [spec],
          length(List.wrap(arguments)) >= arity,
          do: {List.wrap(arguments), type}

    nearest = heads |> Enum.map(&length(elem(&1, 0))) |> Enum.min(fn -> arity end)
    Enum.filter(heads, &(length(elem(&1, 0)) == nearest))
  end

  @doc """
  Returns the types of the fields of a struct, from its `t` type.
  """
  def field_types(context, module) do
    case type_definition(context, module, :t, 0) do
      {:ok, {:%, _, [_module, {:%{}, _, fields}]}} ->
        for {field, type} <- fields, into: %{}, do: {field, type}

      _type ->
        %{}
    end
  end
end
