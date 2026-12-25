defmodule Engine.Compilation.Tracer do
  use GenServer

  import Forge.EngineApi.Messages

  alias Engine.Build
  alias Engine.Module.Loader
  alias Engine.Progress

  @table __MODULE__
  @compiled_file {__MODULE__, :compiled_file}
  @traced_function {__MODULE__, :traced_function}
  @info_version "1"

  def start_link(_) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl GenServer
  def init([]) do
    table = :ets.new(@table, [:named_table, :public, :duplicate_bag, write_concurrency: true])
    {:ok, table}
  end

  # calls from unsaved editor text are returned with the compile result instead of written
  def document_compile(fun) do
    :ets.insert(@table, {:document_compile, true})

    try do
      result = fun.()
      {result, take(@table, {:document_compile, :defined})}
    after
      :ets.delete(@table, :document_compile)
    end
  end

  def trace(:start, %Macro.Env{} = env) do
    Process.put(@compiled_file, env.file)
    Process.delete(@traced_function)
    :ok
  end

  # The lexical tracker identifies the file being compiled across its events.
  def trace({kind, meta, module, name, arity}, %Macro.Env{} = env)
      when kind in [:imported_function, :imported_macro] do
    trace_environment(env)

    with line when is_integer(line) <- meta[:line],
         column when is_integer(column) <- meta[:column] do
      call = {line, column, Atom.to_string(module), Atom.to_string(name), arity}
      :ets.insert(@table, {{env.lexical_tracker, :pending, env.module}, {env.file, call}})
    end

    :ok
  end

  def trace({:on_module, module_binary, _filename}, %Macro.Env{} = env) do
    calls = take(@table, {env.lexical_tracker, :pending, env.module})
    traced = take(@table, {env.lexical_tracker, :environment, env.module})

    if :ets.member(@table, :document_compile) do
      own = for {file, call} <- calls, file == env.file, do: call
      :ets.insert(@table, {{:document_compile, :defined}, {env.module, own}})
    else
      write_info(env.module, env.file, info(env.file, calls, traced, module_binary))
    end

    message = extract_module_updated(env.module, module_binary, env.file)
    maybe_report_progress(env.file)
    Engine.broadcast(message)
    :ok
  end

  # a module that failed to compile never reached on_module
  def trace(:stop, %Macro.Env{} = env) do
    Process.delete(@compiled_file)
    Process.delete(@traced_function)
    :ets.match_delete(@table, {{env.lexical_tracker, :_, :_}, :_})
    :ok
  end

  def trace(_event, env) do
    trace_environment(env)
  end

  def extract_module_updated(module, module_binary, filename) do
    if !Loader.ensure_loaded?(module) do
      :code.load_binary(module, [], module_binary)
    end

    functions = module.__info__(:functions)
    macros = module.__info__(:macros)

    struct =
      if function_exported?(module, :__struct__, 0) do
        module.__struct__()
        |> Map.from_struct()
        |> Enum.map(fn {k, v} ->
          %{field: k, required?: !is_nil(v)}
        end)
      end

    module_updated(
      file: filename,
      functions: functions,
      macros: macros,
      name: module,
      struct: struct
    )
  end

  # a build from an older Expert has no info files, so one forced compile writes them;
  # a compile with errors can leave modules behind, so it does not tag and the engine
  # forces again at its next start
  def force_info?(build_path) do
    forced = {__MODULE__, :forced, build_path}

    if tagged?(build_path) or :persistent_term.get(forced, false) do
      false
    else
      :persistent_term.put(forced, true)
      true
    end
  end

  def tagged?(build_path), do: File.read(tag_path(build_path)) == {:ok, @info_version}

  def tag(build_path, {status, _diagnostics}) when status in [:ok, :noop],
    do: File.write!(tag_path(build_path), @info_version)

  def tag(_build_path, _result), do: :ok

  defp tag_path(build_path), do: Path.join(build_path, ".expert_info")

  # Mix deletes a removed module's beam and leaves the file next to it behind;
  # the imported calls files of older Experts are not read anymore
  def prune_info(build_path) do
    for ebin <- Path.wildcard(Path.join(build_path, "lib/*/ebin")) do
      names = File.ls!(ebin)

      beams =
        for name <- names,
            Path.extname(name) == ".beam",
            into: MapSet.new(),
            do: Path.rootname(name)

      for name <- names,
          Path.extname(name) == ".imported_calls" or
            (Path.extname(name) == ".expert_info" and
               not MapSet.member?(beams, Path.rootname(name))),
          do: File.rm!(Path.join(ebin, name))
    end

    :ok
  end

  defp write_info(module, file, info) do
    # only an app has a compile path, and only .ex files get beams there
    if Mix.Project.config()[:app] && Path.extname(file) == ".ex" do
      path = Path.join(Mix.Project.compile_path(), "#{module}.expert_info")
      File.write!(path, :erlang.term_to_binary(info, [:compressed]))
    end
  end

  # the code of a function defined from another file (EEx.function_from_file/5) is compiled
  # in that function's environment, so its first event in the file gives the environment
  defp trace_environment(%Macro.Env{function: function, file: file} = env)
       when function != nil do
    traced = {env.module, function, file}

    if Process.get(@compiled_file) not in [nil, file] and Process.get(@traced_function) != traced do
      Process.put(@traced_function, traced)
      environment = {file, function, env.aliases, env.functions ++ env.macros}
      :ets.insert(@table, {{env.lexical_tracker, :environment, env.module}, environment})
    end

    :ok
  end

  defp trace_environment(_env), do: :ok

  # calls in code from another file have that file's positions, so they go under it;
  # macro-generated code carries the macro's file, so only declared resources are kept
  defp info(compiled, calls, traced, binary) do
    files = for {file, _call} <- calls, uniq: true, do: file
    foreign = Enum.uniq(files ++ for({file, _, _, _} <- traced, do: file)) -- [compiled]
    resources = if foreign == [], do: MapSet.new(), else: resources(binary)

    for file <- [compiled | foreign],
        path = Path.expand(file),
        file == compiled or MapSet.member?(resources, path),
        into: %{} do
      environments =
        for {^file, {function, arity}, aliases, imports} <- traced, uniq: true do
          %{
            function: {Atom.to_string(function), arity},
            aliases:
              Map.new(aliases, fn {as, module} -> {Module.split(as), Atom.to_string(module)} end),
            imports:
              for(
                {module, names} <- imports,
                {name, arity} <- names,
                do: {Atom.to_string(module), Atom.to_string(name), arity}
              )
          }
        end

      entry = %{calls: for({^file, call} <- calls, do: call), environments: environments}
      {Forge.Path.normalize(path), entry}
    end
  end

  defp resources(binary) do
    {:ok, {_, [attributes: attributes]}} = :beam_lib.chunks(binary, [:attributes])

    for {:external_resource, paths} <- attributes,
        path <- paths,
        is_binary(path),
        into: MapSet.new(),
        do: Path.expand(path)
  end

  defp take(table, key) do
    for {_key, value} <- :ets.take(table, key), do: value
  end

  defp maybe_report_progress(file) do
    with ".ex" <- Path.extname(file),
         token when not is_nil(token) <- Build.get_progress_token() do
      Progress.report(token, message: progress_message(file))
    end
  end

  defp progress_message(file) do
    relative_path_elements =
      file
      |> Path.relative_to_cwd()
      |> Path.split()

    base_dir = List.first(relative_path_elements)
    file_name = List.last(relative_path_elements)

    "compiling: " <> Path.join([base_dir, "...", file_name])
  end
end
