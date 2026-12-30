defmodule Engine.Completion do
  alias Engine.Completion.Callables
  alias Engine.Completion.Context
  alias Engine.Completion.Fields
  alias Engine.Completion.Modules
  alias Engine.Completion.Types
  alias Forge.Ast
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate

  @typespec_contexts [:spec, :type, :callback, :macrocallback]
  @bitstring_options ~w(big binary bits bitstring bytes float integer little native signed size unit unsigned utf8 utf16 utf32)

  @doc """
  Returns the candidates from the document and the compiled modules, and
  what to look up in the index for the rest of the project.
  """
  def complete(%Env{} = env) do
    context = Context.new(env)

    %{context | piped: Fields.piped_type(context), access_keys: Fields.access_keys(context)}
    |> suggestions(Code.Fragment.cursor_context(env.prefix))
    |> Enum.split_with(&is_struct/1)
  end

  defp suggestions(%{env: env} = context, cursor_context) do
    aliased = multi_alias(context.source.code)

    cond do
      Env.in_context?(env, :struct_field_key) ->
        Fields.in_struct(context)

      aliased ->
        typed =
          case cursor_context do
            {:alias, typed} -> List.to_string(typed)
            _ -> ""
          end

        Modules.complete(context, aliased <> "." <> typed)

      Env.in_context?(env, :struct_reference) ->
        expand(cursor_context, context)

      Env.in_context?(env, :bitstring) ->
        bitstring_options(context, cursor_context)

      callback_head?(context.source.code) ->
        Callables.callbacks(context, typed_name(cursor_context))

      Enum.any?(@typespec_contexts, &Env.in_context?(env, &1)) ->
        typespecs(context, cursor_context)

      true ->
        expand(cursor_context, context)
    end
  end

  # A callback is implemented with `def` or `defmacro`
  defp callback_head?(code) do
    match?(
      [cursor, {define, _, [cursor | _]} | _] when define in [:def, :defmacro],
      Ast.cursor_path(code)
    )
  end

  defp typed_name({:local_or_var, name}), do: List.to_string(name)
  defp typed_name(_cursor_context), do: ""

  defp typespecs(context, {:local_or_var, hint}),
    do: Types.local(context, List.to_string(hint))

  defp typespecs(context, {:dot, path, hint}) do
    hint = List.to_string(hint)

    case Context.typed_module(path, context) do
      {:ok, module} ->
        Modules.nested(context, inspect(module) <> ".", hint) ++
          Types.remote(context, module, hint)

      :error ->
        []
    end
  end

  defp typespecs(context, cursor_context), do: expand(cursor_context, context)

  # The module before the braces in `alias Shop.{Cart, |}`
  defp multi_alias(quoted) do
    case Ast.cursor_path(quoted) do
      [_cursor, {{:., _, [module, :{}]}, _, _} | _] -> Macro.to_string(module)
      _path -> nil
    end
  end

  defp expand({:alias, typed}, context), do: Modules.complete(context, List.to_string(typed))

  defp expand({:alias, {:local_or_var, ~c"__MODULE__"}, typed}, context),
    do: Modules.complete(context, "__MODULE__." <> List.to_string(typed))

  defp expand({:unquoted_atom, typed}, context) do
    typed = List.to_string(typed)

    # The atom in `state[:na|` is one of the keys of `state` when they are known
    with [] <- Fields.in_access(context, typed),
         do: Callables.argument_atoms(context, typed) ++ Modules.erlang(typed)
  end

  defp expand({:sigil, hint}, context) do
    for %{name: "sigil_" <> name} = sigil <- Callables.local(context, "sigil_#{hint}"),
        do: %{sigil | name: "~" <> name}
  end

  defp expand({:module_attribute, hint}, context), do: attributes(context, List.to_string(hint))

  defp expand({:struct, typed}, context) when is_list(typed),
    do: Modules.complete(context, List.to_string(typed))

  defp expand({:struct, {:alias, {:local_or_var, ~c"__MODULE__"}, typed}}, context),
    do: Modules.complete(context, "__MODULE__." <> List.to_string(typed))

  defp expand({:struct, {:local_or_var, typed}}, context),
    do: Callables.local(context, List.to_string(typed))

  defp expand({:struct, {:dot, path, hint}}, context) do
    case Context.typed_module(path, context) do
      {:ok, module} ->
        Modules.nested(context, inspect(module) <> ".", List.to_string(hint))

      :error ->
        []
    end
  end

  defp expand({:dot, path, hint}, context) do
    hint = List.to_string(hint)

    case Context.typed_module(path, context) do
      {:ok, module} when hint == "" and elem(path, 0) != :unquoted_atom ->
        Modules.nested(context, inspect(module) <> ".", hint) ++
          Callables.remote(context, module, hint)

      {:ok, module} ->
        Callables.remote(context, module, hint)

      :error ->
        Fields.after_dot(context, path, hint)
    end
  end

  defp expand({:dot_arity, path, hint}, context) do
    case Context.typed_module(path, context) do
      {:ok, module} -> Callables.remote(context, module, "#{hint}/")
      :error -> []
    end
  end

  defp expand({:local_or_var, hint}, context) do
    hint = List.to_string(hint)

    cond do
      # `%__|` completes to `%__MODULE__{}`
      Env.in_context?(context.env, :struct_reference) ->
        Callables.local(context, hint)

      context.cursor_env.function ->
        Fields.in_map(context, hint) ++
          variables(context, hint) ++ Callables.local(context, hint)

      true ->
        callback_hint = if String.starts_with?("def", hint), do: "", else: hint

        variables(context, hint) ++
          Callables.local(context, hint) ++ Callables.callbacks(context, callback_hint)
    end
  end

  # `:capture_arg` is missing from the `cursor_context` spec, so Dialyzer
  # rejects a clause that only matches it
  defp expand({kind, typed}, _context)
       when kind in [:capture_arg, :block_keyword_or_binary_operator] do
    case List.to_string(typed) do
      "&" <> _ = capture -> [%Candidate.Variable{name: capture}]
      _keyword_or_operator -> []
    end
  end

  defp expand({:local_arity, hint}, context),
    do: Callables.local(context, "#{hint}/")

  defp expand({:local_call, form}, context)
       when form in [~c"alias", ~c"import", ~c"require", ~c"use"],
       do: Modules.complete(context, "")

  defp expand({:operator, ~c"^"}, context), do: variables(context, "")

  defp expand({:operator, ~c"&"}, context),
    do: expression(context) ++ Modules.complete(context, "") ++ Modules.erlang("")

  defp expand({:operator, operator}, context),
    do: Callables.local(context, List.to_string(operator))

  defp expand({:operator_arity, operator}, context),
    do: Callables.local(context, "#{operator}/")

  defp expand(:expr, context),
    do:
      Fields.in_access(context, "") ++
        Callables.argument_atoms(context, "") ++
        Fields.case_patterns(context) ++ Fields.in_map(context, "") ++ expression(context)

  defp expand({:local_call, _name}, context), do: expression(context)
  defp expand({:operator_call, _operator}, context), do: expression(context)
  defp expand({:dot_call, _path, _name}, context), do: expression(context)
  defp expand({:anonymous_call, _call}, context), do: expression(context)
  defp expand(_cursor_context, _context), do: []

  defp expression(context), do: variables(context, "") ++ Callables.local(context, "")

  defp variables(context, hint) do
    names = Enum.filter(context.cursor_env.variables, &Candidate.matches?(&1, hint))
    types = if names == [], do: %{}, else: Fields.variable_types(context, names)
    expected = if types == %{}, do: [], else: Callables.argument_types(context)

    for name <- names do
      type = types[name]
      atoms = for type <- List.wrap(type), atom <- ElixirTypes.Type.atoms(type), do: atom

      %Candidate.Variable{
        name: name,
        type: if(type, do: Callables.printed(type)),
        key?: Enum.any?(atoms, &List.keymember?(context.access_keys, Atom.to_string(&1), 0)),
        rejected?:
          type != nil and expected != [] and
            not Enum.any?(expected, &ElixirTypes.Type.compatible?(type, &1))
      }
    end
  end

  defp attributes(%{cursor_env: %{module: nil}}, _hint), do: []

  defp attributes(context, hint) do
    reserved =
      ["nifs" | ex_unit_tags(context.cursor_env.imports)] ++
        for({name, _info} <- Module.reserved_attributes(), do: Atom.to_string(name))

    set = context.cursor_env.attributes -- reserved
    available = if context.cursor_env.function, do: set, else: set ++ reserved

    for name <- available,
        Candidate.matches?(name, hint),
        do: %Candidate.ModuleAttribute{name: "@" <> name}
  end

  # The tag attributes are only registered when the module compiles
  defp ex_unit_tags(imports) do
    if List.keymember?(imports, ExUnit.Case, 0),
      do: ["describetag", "moduletag", "tag"],
      else: []
  end

  defp bitstring_options(context, cursor_context) do
    hint = typed_name(cursor_context)

    options =
      for option <- @bitstring_options,
          String.starts_with?(option, hint),
          do: %Candidate.BitstringOption{name: option, type: :option}

    options ++ variables(context, hint)
  end

  def print_atoms(names), do: Enum.map(names, &(&1 |> String.to_atom() |> inspect()))
end
