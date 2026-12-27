defmodule Engine.Completion.Fields do
  @moduledoc """
  Struct and map field candidates.
  """

  alias Engine.Completion.Context
  alias Engine.Completion.Shapes
  alias Forge.Ast
  alias Forge.Completion.Candidate

  @doc """
  Returns the fields of `state.user` in `state.user.|`.
  """
  def after_dot(context, path, hint) do
    context
    |> value_fields(dotted(context, path), List.first(Ast.cursor_path(context.source.code)))
    |> Enum.filter(&Candidate.matches?(&1.name, hint))
  end

  @doc """
  Returns the keys of `state` in `%{state | na|}`.
  """
  def in_update(context, hint) do
    case Enum.reject(Ast.cursor_path(context.source.code), &is_list/1) do
      [cursor, {:|, _, [value, _fields]}, {:%{}, _, _} = update | _] when value != cursor ->
        for %{name: name} <- value_fields(context, value, update),
            Candidate.matches?(name, hint),
            do: %Candidate.StructField{name: name, call?: false}

      _path ->
        []
    end
  end

  defp value_fields(_context, nil, _replaced), do: []

  defp value_fields(context, value, replaced) do
    checked =
      Enum.flat_map(checked_maps(context, value, replaced), fn
        {nil, keys} ->
          for key <- keys, do: %Candidate.MapField{name: Atom.to_string(key), call?: true}

        {struct, _keys} ->
          struct_fields(context, struct)
      end)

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

  defp checked_maps(_context, _value, nil), do: []

  # The type checker reads the value from a variable that takes the place of
  # `replaced`. The code has no positions, so each node gets a line of its own.
  defp checked_maps(context, value, replaced) do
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
      ElixirTypes.Type.maps(found.type)
    else
      _no_type -> []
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
