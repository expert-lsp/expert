defmodule Engine.Completion.Fields do
  @moduledoc """
  Struct and map field candidates, and what the type checker gives for the
  code at the cursor.
  """

  alias Engine.Completion.Callables
  alias Engine.Completion.Context
  alias Engine.Completion.Shapes
  alias Forge.Ast
  alias Forge.Completion.Candidate

  @doc """
  Returns the fields of `state.user` in `state.user.|`, and the functions of
  `module` in `module.|`.
  """
  def after_dot(context, path, hint) do
    value = dotted(context, path)
    type = checked_type(context, value, List.first(Ast.cursor_path(context.source.code)))

    fields =
      for field <- value_fields(context, value, type),
          Candidate.matches?(field.name, hint),
          do: field

    fields ++
      for type <- List.wrap(type),
          module <- ElixirTypes.Type.atoms(type),
          module not in [nil, true, false],
          candidate <- Callables.remote(context, module, hint),
          do: candidate
  end

  @doc """
  Returns the keys of `state` in `%{state | na|}` and in `%{na|} = state`.
  """
  def in_map(context, hint) do
    fields =
      case Enum.reject(Ast.cursor_path(context.source.code), &is_list/1) do
        [cursor, {:|, _, [value, _fields]}, {:%{}, _, _} = update | _] when value != cursor ->
          value_fields(context, value, checked_type(context, value, update))

        # The pattern without the cursor binds the value that it matches
        [cursor, {:%{}, meta, fields} = pattern | _] ->
          value = {:%{}, meta, fields -- [cursor]}
          value_fields(context, value, checked_type(context, value, pattern))

        _path ->
          []
      end

    for %{name: name} <- fields,
        Candidate.matches?(name, hint),
        do: %Candidate.StructField{name: name, call?: false}
  end

  @doc """
  Returns the keys of `state` in `state[:na|`, for a map and for a keyword list.
  """
  def in_access(context, hint) do
    for {name, type} <- context.access_keys, Candidate.matches?(name, hint) do
      label = inspect(String.to_atom(name))
      %Candidate.Generic{kind: :enum_member, label: label, detail: type || label}
    end
  end

  @doc """
  Returns the keys of `state` in `state[na|`, each with the type of its value.
  """
  def access_keys(context) do
    case Ast.cursor_path(context.source.code) do
      [cursor, {{:., _, [Access, :get]}, _, [value, cursor]} = access | _] ->
        type = checked_type(context, value, access)

        map_keys =
          for %Candidate.MapField{} = field <- value_fields(context, value, type),
              do: {field.name, field.type}

        keyword_keys =
          for type <- List.wrap(type),
              key <- ElixirTypes.Type.keyword_keys(type),
              do: {Atom.to_string(key), nil}

        Enum.uniq_by(map_keys ++ keyword_keys, &elem(&1, 0))

      _path ->
        []
    end
  end

  @doc """
  Returns the types that the variables `names` have at the cursor.
  """
  def variable_types(context, names) do
    # The type checker reads the variables in a tuple that takes the place of the cursor
    value = {:{}, [], for(name <- names, do: {String.to_atom(name), [], nil})}
    checked = checked(context, value, List.first(Ast.cursor_path(context.source.code)))

    case Enum.find(checked, &(&1.name == :value_at_cursor)) do
      %{line: line} ->
        types = Map.new(checked, &{&1.line, &1.type})

        for {name, line} <- Enum.with_index(names, line + 2),
            type = types[line],
            into: %{},
            do: {name, type}

      nil ->
        %{}
    end
  end

  @doc """
  Returns the patterns of `value` for the first clause of `case value do`.
  """
  def case_patterns(context) do
    patterns =
      case Enum.reject(Ast.cursor_path(context.source.code), &is_list/1) do
        [cursor, {:do, cursor}, {:case, _, [value, _clauses]} = replaced | _] ->
          for type <- List.wrap(checked_type(context, value, replaced)),
              alternative <- alternatives(ElixirTypes.Type.to_quoted(type)),
              pattern <- patterns(alternative),
              do: pattern

        _path ->
          []
      end

    clauses =
      for pattern <- patterns,
          do: %Candidate.Generic{
            kind: :enum_member,
            label: label(pattern),
            snippet: elem(clause(pattern, 1), 0)
          }

    all =
      for [_, _ | _] <- [patterns] do
        {snippets, _stop} = Enum.map_reduce(patterns, 1, &clause/2)

        %Candidate.Generic{
          kind: :enum_member,
          label: Enum.map_join(patterns, " ", &(label(&1) <> " …")),
          snippet: Enum.join(snippets, "\n")
        }
      end

    all ++ clauses
  end

  defp label(pattern), do: String.replace(pattern, "\0", "value") <> " ->"

  # Returns the clause as a snippet with its tab stops numbered from `stop`
  defp clause(pattern, stop) do
    [first | rest] = String.split(pattern, "\0")
    {values, stop} = Enum.map_reduce(rest, stop, &{"${#{&2}:value}" <> &1, &2 + 1})
    {IO.iodata_to_binary([first, values, " ->\n  $#{stop}"]), stop + 1}
  end

  defp alternatives({:dynamic, _, [type]}), do: alternatives(type)
  defp alternatives({:or, _, [left, right]}), do: alternatives(left) ++ alternatives(right)
  defp alternatives(type), do: [type]

  # A value that has no literal is printed as a null byte
  defp patterns({:__block__, _, [atom]}) when is_atom(atom), do: [inspect(atom)]
  defp patterns({:empty_list, _, []}), do: ["[]"]

  defp patterns({:%, _, [{:__aliases__, _, segments}, _fields]}),
    do: ["%#{inspect(Module.concat(segments))}{}"]

  # `{:ok or :error, term()}` has one pattern for each atom
  defp patterns({:{}, _, elements}) do
    if {:..., [], nil} in elements, do: [], else: tuple_patterns(elements)
  end

  defp patterns(_type), do: []

  defp tuple_patterns(elements) do
    elements
    |> Enum.reduce([[]], fn element, tuples ->
      parts = alternatives(element)

      printed =
        if Enum.all?(parts, &match?({:__block__, _, [_atom]}, &1)),
          do: Enum.flat_map(parts, &patterns/1),
          else: ["\0"]

      for tuple <- tuples, element <- printed, do: tuple ++ [element]
    end)
    |> Enum.map(&("{" <> Enum.join(&1, ", ") <> "}"))
  end

  @doc """
  Returns the type of `state` in `state |> na|`.
  """
  def piped_type(context) do
    path = Ast.cursor_path(context.source.code)

    with [cursor | _] <- path,
         {:|>, _, [value, call]} = pipe <- Enum.find(path, &match?({:|>, _, [_, _]}, &1)),
         true <- call == cursor or match?({{:., _, [_module, ^cursor]}, _, _}, call) do
      checked_type(context, value, pipe)
    else
      _no_pipe -> nil
    end
  end

  defp value_fields(_context, nil, _type), do: []

  defp value_fields(context, value, type) do
    checked =
      for type <- List.wrap(type),
          {struct, keys} <- ElixirTypes.Type.maps(type),
          field <- checked_fields(context, struct, keys),
          do: typed(field, type)

    declared =
      context
      |> Shapes.of(value)
      |> Enum.flat_map(fn
        {:struct, module, _fields} ->
          struct_fields(context, module)

        {:map, fields} ->
          for {field, _value} <- fields,
              do: %Candidate.MapField{name: Atom.to_string(field), call?: true}

        _shape ->
          []
      end)

    Enum.uniq_by(checked ++ declared, & &1.name)
  end

  defp typed(%Candidate.MapField{} = field, type),
    do: %{field | type: value_type(type, field.name)}

  defp typed(%Candidate.StructField{type_spec: nil} = field, type),
    do: %{field | type_spec: value_type(type, field.name)}

  defp typed(field, _type), do: field

  defp value_type(type, name) do
    case ElixirTypes.Type.map_fetch(type, String.to_atom(name)) do
      {:ok, type} -> Callables.printed(type)
      :error -> nil
    end
  end

  defp checked_fields(_context, nil, keys),
    do: for(key <- keys, do: %Candidate.MapField{name: Atom.to_string(key), call?: true})

  defp checked_fields(context, struct, _keys), do: struct_fields(context, struct)

  defp checked_type(context, value, replaced) do
    with %{type: type} <-
           Enum.find(checked(context, value, replaced), &(&1.name == :value_at_cursor)),
         do: type
  end

  defp checked(_context, value, replaced) when nil in [value, replaced], do: []

  # The type checker reads the value from a variable that takes the place of
  # `replaced`. The code has no positions, so each node gets a line of its own.
  defp checked(context, value, replaced) do
    {quoted, {_next, line}} =
      Macro.prewalk(context.source.code, {1, nil}, fn
        ^replaced, {line, _found} ->
          variable = {:value_at_cursor, [line: line, column: 1], nil}
          {{:=, [line: line, column: 3], [variable, value]}, {line + 1, line}}

        {:value_at_cursor, _meta, nil} = variable, lines ->
          {variable, lines}

        {name, meta, arguments}, {line, found} when is_list(meta) ->
          {{name, [line: line, column: 1] ++ meta, arguments}, {line + 1, found}}

        node, lines ->
          {node, lines}
      end)

    options = [file: context.env.document.path] ++ Engine.Build.type_options()

    with true <- is_integer(line),
         {:ok, variables} <- ElixirTypes.variables_at(quoted, line, options) do
      variables
    else
      _no_types -> []
    end
  end

  defp dotted(context, path) do
    case Ast.cursor_path(context.source.code) do
      [{:__cursor__, _, [value]} | _] -> value
      _path -> path_value(path)
    end
  end

  # The code before the cursor has no node for an unfinished `state.user.`
  defp path_value({:var, name}), do: {List.to_atom(name), [], nil}
  defp path_value({:module_attribute, name}), do: {:@, [], [{List.to_atom(name), [], nil}]}

  defp path_value({:dot, path, name}),
    do: {{:., [], [path_value(path), List.to_atom(name)]}, [no_parens: true], []}

  defp path_value(_path), do: nil

  @doc """
  Returns the fields of `User` in `%User{na|}`.
  """
  def in_struct(context) do
    {:%, _, [module, _fields]} =
      Enum.find(Ast.cursor_path(context.source.code), &match?({:%, _, _}, &1))

    case Context.written_module(context, module) do
      {:ok, module} -> for field <- struct_fields(context, module), do: %{field | call?: false}
      :error -> []
    end
  end

  defp struct_fields(context, module) do
    types = Shapes.field_types(context, module)

    for field <- Context.field_names(context, module) do
      %Candidate.StructField{
        name: Atom.to_string(field),
        origin: inspect(module),
        call?: true,
        type_spec: if(type = types[field], do: Macro.to_string(type))
      }
    end
  end
end
