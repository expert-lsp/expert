defmodule Engine.Completion.Callables do
  @moduledoc """
  Function, macro and callback candidates.
  """

  alias Engine.Completion.Context
  alias Engine.Completion.Documentation
  alias Engine.Module.Loader
  alias Forge.Ast
  alias Forge.CodeIntelligence.Docs
  alias Forge.Completion.Candidate

  # The compiler adds these to every module or behaviour, only for remote calls
  @reflection_functions ~w(__info__ behaviour_info module_info)
  @reflection [__info__: 1, module_info: 0, module_info: 1]
  @reflection_arguments %{
    {"__info__", 1} => ["atom"],
    {"behaviour_info", 1} => ["key"],
    {"module_info", 1} => ["key"]
  }

  @doc """
  Returns the functions and macros that can be called without a module name: special
  forms, imports and the definitions of the module at the cursor.
  """
  def local(context, hint) do
    imported =
      for {module, imports} <- Enum.group_by(context.cursor_env.imports, &elem(&1, 0)) do
        only = MapSet.new(imports, fn {_module, name, arity} -> {name, arity} end)
        for export <- local_exports(module, hint), {export.name, export.arity} in only, do: export
      end

    # There is no environment when the parser can't recover the code
    imported = if imported == [], do: local_exports(Kernel, hint), else: Enum.concat(imported)

    Kernel.SpecialForms
    |> local_exports(hint)
    |> Enum.concat(imported)
    |> callable_candidates(context)
    |> Enum.concat(current_callables(context, hint))
  end

  defp current_callables(%{cursor_env: %{module: nil}}, _hint), do: []

  defp current_callables(%{cursor_env: %{module: module}} = context, hint) do
    if context.cursor_env.function || definition_name?(context.source.code) do
      context
      |> callables_of(module, hint, [:public, :private])
      # The compiler generates these, and a call to them needs the module name
      |> Enum.reject(&(&1.name in @reflection_functions))
      |> callable_candidates(context)
      |> Enum.concat([{:functions, inspect(module), hint, [:public, :delegate, :private]}])
    else
      []
    end
  end

  # `defp fetch|` can start another clause of a function
  defp definition_name?(code) do
    case Ast.cursor_path(code) do
      [_cursor, _call, {:@, _, _} | _] -> false
      [cursor, {define, _, [cursor | _]} | _] -> is_atom(define) and define != :__block__
      _path -> false
    end
  end

  @doc """
  Returns the public functions and macros of a module.
  """
  def remote(context, module, hint) do
    callable_candidates(callables_of(context, module, hint, [:public]), context) ++
      [{:functions, inspect(module), hint, [:public, :delegate]}]
  end

  # The document can be newer than the compiled module
  defp callables_of(context, module, hint, visibilities) do
    written =
      for export <- written_callables(context, module, hint),
          export.visibility in visibilities,
          into: %{},
          do: {{export.name, export.arity}, export}

    compiled =
      for %{name: name, arity: arity} = export <- exports(module, hint) do
        name_arguments(export, written[{name, arity}][:argument_names])
      end

    Enum.uniq_by(compiled ++ Map.values(written), &{&1.name, &1.arity})
  end

  defp written_callables(context, module, hint) do
    definitions = Context.definitions(context, module)
    reflection = if definitions == %{}, do: [], else: @reflection

    callbacks =
      if definitions == %{}, do: [], else: callback_names(Context.behaviours(context, module))

    for {{name, arity}, {kind, define, argument_names}} <-
          Enum.concat(definitions, Enum.map(reflection, &{&1, {:function, :def, nil}})),
        Candidate.matches?(Atom.to_string(name), arity, hint) do
      visibility = if define in [:defp, :defmacrop, :defguardp], do: :private, else: :public

      module
      |> export(kind, Atom.to_string(name), arity, %{}, callbacks)
      |> Map.put(:visibility, visibility)
      |> name_arguments(argument_names)
    end
  end

  defp name_arguments(export, nil), do: export
  defp name_arguments(export, names), do: %{export | argument_names: names}

  defp local_exports(module, hint),
    do: Enum.reject(exports(module, hint), &(&1.name in @reflection_functions))

  defp exports(module, hint) do
    exports =
      for {_kind, name, arity} = export <- module_exports(module),
          Candidate.matches?(name, arity, hint),
          do: export

    {docs, callbacks} =
      if exports == [],
        do: {%{}, []},
        else:
          {Documentation.function_docs(module, hint),
           callback_names(Context.compiled_behaviours(module))}

    for {kind, name, arity} <- exports,
        do: export(module, kind, name, arity, Map.get(docs, {name, arity}, %{}), callbacks)
  end

  defp export(module, kind, name, arity, docs, callbacks) do
    Map.merge(
      %{
        module: module,
        kind: kind,
        name: name,
        arity: arity,
        visibility: :public,
        argument_names: @reflection_arguments[{name, arity}],
        signature: nil,
        summary: nil,
        deprecated: nil,
        # Default arguments also define the lower arities of a callback
        implementing: {kind, name, docs[:defined_arity] || arity} in callbacks
      },
      docs
    )
  end

  defp callable_candidates([], _context), do: []

  defp callable_candidates(exports, context) do
    signatures = signatures(exports)

    context.env.project
    |> Documentation.callables(
      context.env.document.path,
      Enum.map(exports, &{&1.name, &1.arity, &1.signature})
    )
    |> Enum.zip(signatures)
    |> Enum.zip_with(exports, fn {{argument_names, parens?}, signature}, export ->
      kind = if export.kind == :macro, do: Candidate.Macro, else: Candidate.Function

      metadata =
        export
        |> Map.take([:deprecated, :implementing])
        |> Map.merge(checked(signature, context.piped))
        |> Map.reject(&(!elem(&1, 1)))

      struct(kind,
        name: export.name,
        arity: export.arity,
        argument_names: export.argument_names || argument_names,
        origin: inspect(export.module),
        type: export.kind,
        visibility: export.visibility,
        summary: export.summary,
        metadata: metadata,
        parens?: parens?
      )
    end)
  end

  @doc """
  Returns the atoms that the function called at the cursor names for the
  argument at the cursor, as in `String.upcase(name, :as|`.
  """
  def argument_atoms(context, hint) do
    for type <- argument_types(context),
        atom <- ElixirTypes.Type.atoms(type),
        atom not in [nil, true, false],
        Candidate.matches?(Atom.to_string(atom), hint),
        uniq: true,
        do: %Candidate.Generic{kind: :enum_member, label: inspect(atom)}
  end

  @doc """
  Returns the types that the clauses of the function called at the cursor
  take for the argument at the cursor, as in `String.pad_leading(name, co|`.
  """
  def argument_types(context) do
    with [cursor, call | parents] <-
           Enum.reject(Ast.cursor_path(context.source.code), &is_list/1),
         {modules, name, arguments} <- called(context, call),
         index when is_integer(index) <- Enum.find_index(arguments, &(&1 == cursor)) do
      # The value in front of a pipe is the first argument
      piped = if match?([{:|>, _, [_value, ^call]} | _], parents), do: 1, else: 0

      exports =
        for module <- modules,
            {:function, ^name, arity} <- module_exports(module),
            arity >= length(arguments) + piped,
            do: %{module: module, name: name, arity: arity}

      for {:ok, %{clauses: clauses}} <- signatures(exports),
          {arguments, _returns} <- clauses,
          do: Enum.at(arguments, index + piped)
    else
      _other -> []
    end
  end

  defp called(context, {{:., _, [module, name]}, _, arguments})
       when is_atom(name) and is_list(arguments) do
    with {:ok, module} <- Context.written_module(context, module),
         do: {[module], Atom.to_string(name), arguments}
  end

  defp called(context, {name, _, arguments}) when is_atom(name) and is_list(arguments) do
    name = Atom.to_string(name)
    imported = for {module, ^name, _arity} <- context.cursor_env.imports, uniq: true, do: module
    {imported ++ List.wrap(context.cursor_env.module), name, arguments}
  end

  defp called(_context, _call), do: :error

  # Reads the signatures that the type checker has inferred, and infers the
  # other ones for the next request
  defp signatures(exports) do
    options = [sources: [:builtin, :cache]] ++ Engine.Build.type_options()

    signatures =
      for %{module: module, name: name, arity: arity} <- exports,
          do: ElixirTypes.signature(module, String.to_atom(name), arity, options)

    with [_ | _] = modules <-
           for(
             {export, {:error, :not_inferred}} <- Enum.zip(exports, signatures),
             uniq: true,
             do: export.module
           ),
         {:ok, cache} <- Keyword.fetch(options, :cache) do
      Task.start(fn -> ElixirTypes.Cache.warm(cache, modules) end)
    end

    signatures
  end

  defp checked({:ok, %{clauses: clauses}}, piped) do
    %{
      returns: returns(clauses),
      rejects_piped: piped != nil and Enum.all?(clauses, &rejects?(&1, piped))
    }
  end

  defp checked({:error, _reason}, _piped), do: %{}

  defp rejects?({[first | _arguments], _returns}, piped),
    do: not ElixirTypes.Type.compatible?(piped, first)

  defp rejects?({[], _returns}, _piped), do: true

  defp returns(clauses),
    do: clauses |> Enum.map(&elem(&1, 1)) |> ElixirTypes.Type.union() |> printed()

  @doc """
  Returns the type on one line, with a long one cut. The type `dynamic()`
  gives `nil`.
  """
  def printed(type) do
    printed =
      type
      |> ElixirTypes.Type.to_quoted()
      |> Code.quoted_to_algebra()
      |> Inspect.Algebra.format(:infinity)
      |> IO.iodata_to_binary()

    cond do
      printed == "dynamic()" -> nil
      String.length(printed) > 80 -> String.slice(printed, 0, 79) <> "…"
      true -> printed
    end
  end

  @doc """
  Returns the callbacks and overridable functions of the module at the cursor.
  """
  def callbacks(context, hint) do
    callbacks =
      for behaviour <- Context.behaviours(context, context.cursor_env.module),
          {_name, entries} <- Documentation.docs(behaviour).callbacks,
          %Docs.Entry{} = entry <- entries,
          Candidate.matches?(Atom.to_string(entry.name), hint),
          do: {behaviour, entry}

    signatures =
      for {_behaviour, entry} <- callbacks,
          do: {Atom.to_string(entry.name), entry.arity, List.first(entry.signature ++ entry.defs)}

    context.env.project
    |> Documentation.callables(context.env.document.path, signatures)
    |> Enum.zip_with(callbacks, fn {argument_names, _parens?}, {behaviour, entry} ->
      %Candidate.Callback{
        name: Atom.to_string(entry.name),
        arity: entry.arity,
        argument_names: argument_names || numbered_names(entry.arity),
        origin: inspect(behaviour),
        summary: Documentation.doc(entry.doc),
        spec: Enum.join(entry.defs, "\n"),
        metadata: %{},
        type: :callback
      }
    end)
    |> Enum.concat(overridables(context, hint))
    |> Enum.uniq_by(&{&1.name, &1.arity})
  end

  # `use` can also define overridable functions that are not callbacks
  defp overridables(%{cursor_env: %{module: module}} = context, hint) do
    definitions = Context.definitions(context, module)

    functions =
      for {^module, {name, arity}} <- context.source.overridables,
          is_map_key(definitions, {name, arity}),
          Candidate.matches?(Atom.to_string(name), hint),
          do: {Atom.to_string(name), arity}

    docs = if functions == [], do: %{}, else: Documentation.function_docs(module, hint)

    signatures =
      for {name, arity} <- functions, do: {name, arity, docs[{name, arity}][:signature]}

    context.env.project
    |> Documentation.callables(context.env.document.path, signatures)
    |> Enum.zip_with(functions, fn {argument_names, _parens?}, {name, arity} ->
      %Candidate.Callback{
        name: name,
        arity: arity,
        argument_names: argument_names || numbered_names(arity),
        summary: docs[{name, arity}][:summary],
        metadata: %{},
        type: :callback
      }
    end)
  end

  defp numbered_names(arity), do: Enum.map(1..arity//1, &"arg#{&1}")

  defp callback_names(behaviours) do
    for behaviour <- behaviours,
        Loader.ensure_loaded?(behaviour),
        function_exported?(behaviour, :behaviour_info, 1),
        {name, arity} <- behaviour.behaviour_info(:callbacks),
        do: exported(name, arity)
  end

  defp module_exports(module) do
    if Context.loaded?(module),
      do: for({name, arity} <- module.module_info(:exports), do: exported(name, arity)),
      else: []
  end

  # A macro is compiled to a function that also takes the caller
  defp exported(name, arity) do
    case Atom.to_string(name) do
      "MACRO-" <> macro -> {:macro, macro, arity - 1}
      function -> {:function, function, arity}
    end
  end
end
