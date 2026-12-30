defmodule Engine.Completion.Fields do
  @moduledoc """
  Struct and map field candidates.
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
    case Ast.cursor_path(context.source.code) do
      [cursor, {{:., _, [Access, :get]}, _, [value, cursor]} = access | _] ->
        type = checked_type(context, value, access)

        map_keys =
          for %Candidate.MapField{name: name} <- value_fields(context, value, type), do: name

        keyword_keys =
          for type <- List.wrap(type),
              key <- ElixirTypes.Type.keyword_keys(type),
              do: Atom.to_string(key)

        for name <- Enum.uniq(map_keys ++ keyword_keys),
            Candidate.matches?(name, hint),
            do: %Candidate.MapField{name: inspect(String.to_atom(name)), call?: false}

      _path ->
        []
    end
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
          do: field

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

  defp checked_fields(_context, nil, keys),
    do: for(key <- keys, do: %Candidate.MapField{name: Atom.to_string(key), call?: true})

  defp checked_fields(context, struct, _keys), do: struct_fields(context, struct)

  defp checked_type(_context, value, replaced) when nil in [value, replaced], do: nil

  # The type checker reads the value from a variable that takes the place of
  # `replaced`. The code has no positions, so each node gets a line of its own.
  defp checked_type(context, value, replaced) do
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
         {:ok, found} <- ElixirTypes.type_at(quoted, line, 1, options) do
      found.type
    else
      _no_type -> nil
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
