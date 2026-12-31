defmodule Engine.Mix do
  alias Engine.Build.Isolation
  alias Forge.Internet
  alias Forge.Project

  require Logger

  @modules_key {__MODULE__, :root_modules}

  def loaded? do
    not is_nil(Mix.Project.get())
  end

  def project_file?(path) do
    path = Path.expand(path)

    Path.basename(path) == "mix.exs" or
      case Engine.get_project() do
        %Project{} = project ->
          project_path = Project.mix_exs_path(project)
          is_binary(project_path) and Path.expand(project_path) == path

        nil ->
          false
      end
  end

  @doc "Reloads the saved Mix project and runs the build before releasing the project lock."
  def reload_project(%Project{} = project, fun \\ fn _project -> {:ok, []} end) do
    with_lock(fn ->
      File.cd!(Project.root_path(project), fn ->
        case load_project(project) do
          {:ok, loaded, diagnostics} ->
            Engine.set_project(loaded)
            Project.put_config(loaded, Mix.Project.config())
            {status, build_diagnostics} = fun.(loaded)

            {status, diagnostics ++ build_diagnostics}

          {:error, diagnostics} ->
            mark_project_unavailable(project)
            {:error, diagnostics}
        end
      end)
    end)
  end

  defp load_project(project) do
    clear_project()
    Project.put_config(project, [])
    path = Project.mix_exs_path(project)
    env = Mix.env()
    target = Mix.target()
    compiler_options = Code.compiler_options()

    try do
      Code.compiler_options(
        tracers: [],
        ignore_module_conflict: true,
        no_warn_undefined: :all,
        relative_paths: false
      )

      Mix.ProjectStack.post_config([prune_code_paths: false] ++ workspace_config(project))

      case Isolation.with_diagnostics(path, fn -> compile_project_file(project, path) end) do
        {:ok, loaded, diagnostics} ->
          {:ok, loaded, diagnostics}

        {:error, diagnostics} ->
          unload_modules(modules_loaded_from(path))
          clear_project()
          {:error, diagnostics}
      end
    after
      Code.compiler_options(compiler_options)
      Mix.env(env)
      Mix.target(target)
    end
  end

  defp compile_project_file(project, path) do
    modules = for {module, _binary} <- Code.compile_file(path), do: module
    :persistent_term.put(@modules_key, modules)
    module = Mix.Project.get()
    file = Mix.Project.project_file()

    if is_nil(module) or not is_binary(file) or Path.expand(file) != Path.expand(path) do
      Mix.raise("mix.exs does not define a Mix project")
    end

    Mix.Task.run(:loadconfig)
    Project.set_project_module(project, module)
  end

  defp clear_project do
    for {app, values} <- Mix.State.read_cache(Mix.Tasks.Loadconfig) || [],
        app == :logger or app not in Engine.required_apps(),
        {key, _value} <- values do
      Application.delete_env(app, key, persistent: true)
    end

    # Mix caches each dependency's project module and source path. Collect these
    # before clearing the cache, including children from a failed dependency load.
    children =
      for {{Mix.State, {:app, _app}}, {module, _file}} <- :persistent_term.get(),
          is_atom(module) and not is_nil(module),
          do: module

    modules = pop_projects(:persistent_term.get(@modules_key, []) ++ children)
    Mix.ProjectStack.clear_stack()
    Mix.State.clear_cache()
    Mix.Task.clear()
    :persistent_term.erase(@modules_key)
    unload_modules(Enum.uniq(modules))
  end

  defp pop_projects(modules) do
    case Mix.Project.pop() do
      nil -> modules
      %{name: nil} -> pop_projects(modules)
      %{name: module} -> pop_projects([module | modules])
    end
  end

  defp unload_modules(modules) do
    Enum.each(modules, fn module ->
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end)

    if Process.whereis(Engine.Module.Loader) do
      Engine.Module.Loader.forget(modules)
    end
  end

  defp modules_loaded_from(path) do
    path = Path.expand(path)

    for {module, []} <- :code.all_loaded(),
        source when not is_nil(source) <- [module.module_info(:compile)[:source]],
        Path.expand(to_string(source)) == path,
        do: module
  end

  defp mark_project_unavailable(%Project{} = project) do
    Engine.set_project(Project.set_project_module(project, nil))
    Project.put_config(project, [])
  end

  def ensure_hex_and_rebar do
    if Internet.connected_to_internet?() do
      Mix.Task.run("local.hex", ~w(--force --if-missing))
      Mix.Task.run("local.rebar", ~w(--force --if-missing))
      :ok
    else
      Logger.warning("Could not connect to hex.pm, dependencies will not be fetched")
      :ok
    end
  end

  def in_project(fun) do
    case Engine.get_project() do
      %Project{} = project ->
        in_project(project, fun)

      _ ->
        {:error, :not_project_node}
    end
  end

  def in_project(%Project{kind: kind}, fun) when kind in [:bare, :script] do
    run_and_normalize(fn -> fun.(nil) end)
  end

  def in_project(%Project{kind: :mix} = project, fun) do
    with_lock(fn ->
      case Engine.get_project() do
        %Project{root_uri: root_uri, entropy: entropy, project_module: nil}
        when root_uri == project.root_uri and entropy == project.entropy ->
          {:error, :project_not_loaded}

        _ ->
          project = current_project(project)
          run_and_normalize(fn -> in_loaded_project(project, fun) end)
      end
    end)
  end

  defp current_project(project) do
    case Engine.get_project() do
      %Project{root_uri: root_uri, entropy: entropy} = current
      when root_uri == project.root_uri and entropy == project.entropy ->
        current

      _ ->
        project
    end
  end

  def deps_paths do
    :persistent_term.get({__MODULE__, :deps_paths}, %{})
  end

  # We compile dependencies from .expert/deps, but users should only ever see the
  # files in their own deps directory.
  def fetch_project_file(path) do
    project_deps_path = :persistent_term.get({__MODULE__, :project_deps_path}, nil)
    project_file = Project.project_file(path, project_deps_path)

    if project_file == path or File.regular?(project_file),
      do: {:ok, project_file},
      else: {:error, :not_fetched}
  end

  # We override `deps_path` and `lockfile` when we load the project, so we need to
  # read the original values from mix.exs.
  def path_from_mix_exs(%Project{project_module: project_module} = project, key, default) do
    config = if project_module, do: project_module.project(), else: []

    Path.expand(config[key] || default, Project.root_path(project))
  end

  @doc "Returns evaluated Mix configuration from the project's runtime."
  def project_configuration(%Project{kind: :script}) do
    build_path = System.fetch_env!("MIX_BUILD_PATH")

    dependency_apps =
      case File.ls(Path.join(build_path, "lib")) do
        {:ok, apps} -> Enum.map(apps, &String.to_atom/1)
        {:error, _} -> []
      end

    {:ok, %{build_path: build_path, dependency_apps: dependency_apps}}
  end

  def project_configuration(%Project{kind: :mix} = project) do
    in_project(project, fn project_module ->
      dependencies =
        run_and_normalize(fn ->
          Mix.Dep.clear_cached()
          Mix.Project.clear_deps_cache()
          Mix.Project.deps_apps()
        end)

      %{
        root_path: File.cwd!(),
        config: Mix.Project.config(),
        project_config: project_module.project(),
        build_path: Mix.Project.build_path(),
        deps_path:
          path_from_mix_exs(
            %Project{project | project_module: project_module},
            :deps_path,
            "deps"
          ),
        apps_paths: Mix.Project.apps_paths(),
        elixirc_paths: run_and_normalize(&elixirc_paths/0),
        dependency_apps: dependencies,
        env: Mix.env(),
        target: Mix.target(),
        build_root: System.get_env("MIX_BUILD_ROOT")
      }
    end)
  end

  @doc "Returns the Mix projects that extensions can apply to."
  def extension_projects(%Project{kind: :mix} = project) do
    in_project(project, fn project_module ->
      root_path = Project.root_path(project)
      config = Mix.Project.config()
      settings = extensions(config)
      app = config[:app]
      root = mix_project(app, root_path, List.wrap(app) ++ Mix.Project.deps_apps(), settings)

      # The index finds the extensions of the whole umbrella, but not which children
      # depend on them, and an extension only applies to the children that do.
      children =
        for {app, path} <- Mix.Project.apps_paths() || %{} do
          path = Path.expand(path, root_path)
          dependencies = Map.keys(Mix.Project.deps_tree(parents: [app]))
          mix_project(app, path, dependencies, Map.merge(settings, child_extensions(app, path)))
        end

      %{
        build_path: Mix.Project.build_path(),
        config: project_module.project(),
        mix_projects: [root | children]
      }
    end)
  end

  def extension_projects(%Project{}) do
    {:ok, %{build_path: nil, config: [], mix_projects: []}}
  end

  defp mix_project(app, path, dependencies, settings) do
    %{
      app: app && Atom.to_string(app),
      path: path,
      dependencies: Enum.map(dependencies, &Atom.to_string/1),
      settings: settings
    }
  end

  defp child_extensions(app, path) do
    Engine.with_lock(Engine.Mix.StackMutation, fn ->
      Mix.Project.in_project(app, path, fn _module -> extensions(Mix.Project.config()) end)
    end)
  end

  # Releases rename the `:expert` atom, so we build the key from a string.
  defp extensions(config) do
    expert = Keyword.get(config, String.to_atom("expert"), [])

    for {app, setting} <- Keyword.get(expert, :extensions, []),
        into: %{},
        do: {Atom.to_string(app), setting}
  end

  defp elixirc_paths do
    case Mix.Project.apps_paths() do
      nil ->
        expanded_elixirc_paths()

      apps ->
        Enum.flat_map(apps, fn {app, path} ->
          Engine.with_lock(Engine.Mix.StackMutation, fn ->
            Mix.Project.in_project(app, path, fn _module -> expanded_elixirc_paths() end)
          end)
        end)
    end
  end

  defp expanded_elixirc_paths,
    do: Enum.map(Mix.Project.config()[:elixirc_paths], &Path.expand/1)

  def deps_formatter_opts do
    {_, formatter_opts} = :persistent_term.get({__MODULE__, :deps_formatter}, {%{}, %{}})
    formatter_opts
  end

  defp ensure_project_loaded(%Project{kind: :mix, project_module: nil} = project) do
    load_project_from_mix_exs(project)
  end

  defp ensure_project_loaded(%Project{} = project), do: project

  defp load_project_from_mix_exs(%Project{} = project) do
    mix_exs_dir = project |> Project.mix_exs_path() |> Path.dirname()

    # Mix.Project.in_project/4 loads and caches the mix.exs module, but pushes
    # and pops it to do so, which is why it runs under the same StackMutation
    # lock as the push that follows it.
    Mix.Project.in_project(
      Project.atom_name(project),
      mix_exs_dir,
      workspace_config(project),
      fn project_module ->
        Project.set_project_module(project, project_module)
      end
    )
  end

  defp in_loaded_project(%Project{} = project, fun) do
    File.cd!(Project.root_path(project), fn ->
      with_pushed_project(project, fn project_module ->
        fun.(project_module)
      end)
    end)
  end

  # Only the push and the pop take the StackMutation lock, never fun: it is a
  # whole compile under in_project/2, and formatter resolution is what #804 took
  # out from under a lock.
  defp with_pushed_project(%Project{} = project, fun) do
    {ownership, project_module} =
      Engine.with_lock(Engine.Mix.StackMutation, fn -> push_or_borrow(project) end)

    try do
      fun.(project_module)
    after
      Engine.with_lock(Engine.Mix.StackMutation, fn -> release_project(ownership) end)
    end
  end

  def record_deps(%Project{} = project) do
    put_persistent(
      {__MODULE__, :project_deps_path},
      path_from_mix_exs(project, :deps_path, "deps")
    )

    deps_paths = Mix.Project.deps_paths()
    put_persistent({__MODULE__, :deps_paths}, deps_paths)
    record_deps_formatter_opts(project, deps_paths)
  rescue
    ex ->
      Logger.warning("Could not record dependency formatter options: #{Exception.message(ex)}")
  end

  defp record_deps_formatter_opts(%Project{} = project, deps_paths) do
    project_config = Mix.Project.config()
    imported_deps = imported_formatter_deps(Project.root_path(project))
    key = {__MODULE__, :deps_formatter}
    {previous_sources, previous_opts} = :persistent_term.get(key, {%{}, %{}})

    {sources, formatter_opts} =
      Enum.reduce(imported_deps, {%{}, %{}}, fn dep, {sources, formatter_opts} ->
        with {:ok, dep_path} <- Map.fetch(deps_paths, dep),
             formatter_path = Path.join(dep_path, ".formatter.exs"),
             {:ok, contents} <- File.read(formatter_path) do
          source = {formatter_path, contents, project_config}

          opts =
            if previous_sources[dep] == source do
              previous_opts[dep]
            else
              {opts, _binding} = Code.eval_file(formatter_path)
              true = Keyword.keyword?(opts)
              opts
            end

          {Map.put(sources, dep, source), Map.put(formatter_opts, dep, opts)}
        else
          _ -> {sources, formatter_opts}
        end
      end)

    put_persistent(key, {sources, formatter_opts})
  end

  defp imported_formatter_deps(root_path) do
    root_path
    |> collect_formatter_deps(MapSet.new())
    |> MapSet.to_list()
  end

  defp collect_formatter_deps(dir, deps) do
    formatter_path = Path.join(dir, ".formatter.exs")

    with true <- File.regular?(formatter_path),
         {opts, _binding} <- Code.eval_file(formatter_path) do
      deps = Enum.reduce(Keyword.get(opts, :import_deps, []), deps, &MapSet.put(&2, &1))

      opts
      |> Keyword.get(:subdirectories, [])
      |> Enum.flat_map(&Path.wildcard(Path.expand(&1, dir)))
      |> Enum.reduce(deps, &collect_formatter_deps/2)
    else
      _ -> deps
    end
  end

  defp put_persistent(key, value) do
    if :persistent_term.get(key, :missing) != value do
      :persistent_term.put(key, value)
    end
  end

  # Mix.Project.config/0 only reflects the project while it is on the project
  # stack, and Mix.Project.push/3 refuses a module that is already there, so a
  # project someone else pushed is borrowed and left for them to pop. Callers
  # hold the StackMutation lock.
  defp push_or_borrow(%Project{} = project) do
    if module = pushed_module(project) do
      {:borrowed, module}
    else
      project = ensure_project_loaded(project)
      push_project(project)
      {:pushed, project.project_module}
    end
  end

  defp release_project(:borrowed), do: :ok
  defp release_project(:pushed), do: Mix.Project.pop()

  defp pushed_module(%Project{} = project) do
    project_file = Mix.Project.project_file()

    if is_binary(project_file) and
         normalize_path(project_file) == normalize_path(Project.mix_exs_path(project)) do
      Mix.Project.get()
    end
  end

  defp normalize_path(path) do
    path
    |> Forge.Path.normalize()
    |> Path.expand()
  end

  defp push_project(%Project{} = project) do
    config = workspace_config(project)
    Mix.ProjectStack.post_config(config)

    try do
      Mix.Project.push(
        project.project_module,
        Project.mix_exs_path(project),
        Project.atom_name(project)
      )
    rescue
      ex ->
        # Only a successful push consumes the post_config; leaving it behind
        # would give the next project Mix pushes the engine's paths.
        config |> Keyword.keys() |> Enum.each(&Mix.ProjectStack.pop_post_config/1)
        reraise ex, __STACKTRACE__
    end
  end

  # We fetch and compile dependencies in the .expert directory, so that we never
  # modify the project's deps or mix.lock.
  defp workspace_config(%Project{} = project) do
    [
      build_path: Project.versioned_build_path(project),
      deps_path: Project.deps_path(project),
      lockfile: Project.workspace_path(project, "mix.lock")
    ]
  end

  defp run_and_normalize(fun) do
    fun.()
    |> normalize_result()
  rescue
    ex ->
      exception_error(ex, __STACKTRACE__)
  end

  defp normalize_result(result) do
    case result do
      error when is_tuple(error) and elem(error, 0) == :error ->
        error

      ok when is_tuple(ok) and elem(ok, 0) == :ok ->
        ok

      other ->
        {:ok, other}
    end
  end

  defp exception_error(exception, stacktrace) do
    blamed = Exception.blame(:error, exception, stacktrace)
    {:error, {:exception, blamed, stacktrace}}
  end

  defp with_lock(fun) do
    Engine.with_lock(__MODULE__, fun)
  end
end
