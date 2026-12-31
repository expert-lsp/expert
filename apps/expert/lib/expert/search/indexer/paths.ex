defmodule Expert.Search.Indexer.Paths do
  alias Expert.EngineApi
  alias Expert.Project.MixProject
  alias Forge.Document
  alias Forge.Project

  @indexable_extensions [".ex", ".exs"]

  defstruct source_paths: [], beam_paths: [], applications: %{}, deps_path: nil, root_mapping: nil

  @type t :: %__MODULE__{
          source_paths: [Path.t()],
          beam_paths: [Path.t()],
          applications: %{optional(Path.t()) => atom()},
          root_mapping: {Path.t(), Path.t()} | nil,
          deps_path: Path.t() | nil
        }

  def for_project(%Project{} = project) do
    for_project(project, &EngineApi.project_configuration(project, &1))
  end

  @doc "Discovers source files and existing build output with the project's local Mix configuration."
  def from_disk(%Project{kind: :script} = project) do
    %__MODULE__{source_paths: [Project.script_path(project)]}
  end

  def from_disk(%Project{} = project), do: for_project(project, &MixProject.configuration/1)

  def for_project(%Project{kind: :bare} = project, _configuration) do
    %__MODULE__{source_paths: source_files(Project.root_path(project), [], [])}
  end

  def for_project(%Project{kind: :script} = project, configuration) do
    artifacts =
      case configuration.(project) do
        {:ok, info} -> application_beams(info.build_path, info.dependency_apps)
        {:error, _} -> []
      end

    %__MODULE__{
      source_paths: [Project.script_path(project)],
      beam_paths: Enum.map(artifacts, &elem(&1, 0)),
      applications: Map.new(artifacts, fn {path, app} -> {Path.dirname(path), app} end)
    }
  end

  def for_project(%Project{} = project, configuration) do
    root = Project.root_path(project)

    case configuration.(project) do
      {:ok, info} ->
        {configured_apps, dependency_roots} =
          configured_dependencies(root, info, configuration, [])

        resolved_apps =
          case info.dependency_apps do
            {:ok, apps} -> apps
            {:error, _} -> []
          end

        dependency_apps = Enum.uniq(resolved_apps ++ configured_apps)

        project_apps =
          case info.apps_paths do
            nil -> List.wrap(info.config[:app])
            apps -> Map.keys(apps)
          end

        dependency_roots = Enum.uniq([info.deps_path | dependency_roots])
        build_root = configured_build_root(root, info)
        relative_build_root = Path.relative_to(build_root, root)
        build_roots = Enum.map([root | dependency_roots], &Path.expand(relative_build_root, &1))

        excluded = [
          Project.workspace_path(project),
          info.build_path,
          build_root | dependency_roots ++ build_roots
        ]

        sources = source_files(root, excluded, elixirc_paths(root, info))
        dependencies = application_beams(info.build_path, dependency_apps)
        project_beams = application_beams(info.build_path, project_apps)
        artifacts = Enum.uniq(dependencies ++ project_beams)
        applications = Map.new(artifacts, fn {path, app} -> {Path.dirname(path), app} end)

        %__MODULE__{
          source_paths: sources,
          beam_paths: Enum.map(artifacts, &elem(&1, 0)),
          applications: applications,
          root_mapping: root_mapping(root, info.root_path),
          deps_path: info.deps_path
        }

      {:error, _} ->
        excluded = [
          Project.workspace_path(project),
          Path.join(root, "deps"),
          Path.join(root, "_build")
        ]

        %__MODULE__{source_paths: source_files(root, excluded, [Path.join(root, "lib")])}
    end
  end

  # Mix records physical paths in BEAM metadata. Keep the same paths as the
  # source index when the workspace was opened through a symlink.
  defp root_mapping(root, physical) do
    if Forge.Path.normalize(root) != Forge.Path.normalize(physical), do: {physical, root}
  end

  def workspace_path(path, nil), do: path

  def workspace_path(path, {physical, root}) do
    if Forge.Path.contains?(path, physical) and not Forge.Path.contains?(path, root) do
      root |> Path.join(Path.relative_to(path, physical)) |> Forge.Path.native()
    else
      path
    end
  end

  defp elixirc_paths(_root, %{elixirc_paths: {:ok, paths}}), do: paths

  defp elixirc_paths(root, info) do
    app_paths = if info.apps_paths, do: Map.values(info.apps_paths), else: ["."]
    Enum.map(app_paths, &Path.expand(Path.join(&1, "lib"), root))
  end

  defp source_files(root, excluded, elixirc_paths) do
    ignored = root |> git_ignored() |> Enum.reject(&compiled?(&1, elixirc_paths))
    excluded = MapSet.new(excluded ++ ignored, &Forge.Path.normalize/1)

    root
    |> Forge.Path.normalize()
    |> source_files_in(excluded)
    |> Enum.sort()
    |> Forge.Path.native_paths()
    |> Enum.uniq()
  end

  # A root inside an ignored directory is indexed whole, since its enclosing
  # repository ignores every file in it.
  defp git_ignored(root) do
    with git when is_binary(git) <- System.find_executable("git"),
         {_, 1} <-
           System.cmd(git, ~w(check-ignore --quiet .), cd: root, stderr_to_stdout: true),
         {output, 0} <-
           System.cmd(
             git,
             ~w(ls-files --others --ignored --exclude-standard --directory -z),
             cd: root
           ) do
      for path <- String.split(output, <<0>>, trim: true),
          do: Path.join(root, String.trim_trailing(path, "/"))
    else
      _ -> []
    end
  end

  # Mix compiles every file under elixirc_paths whether git ignores it or not,
  # so those stay indexed, and an ignored folder that holds one is walked whole.
  defp compiled?(path, elixirc_paths) do
    Enum.any?(elixirc_paths, &(Forge.Path.contains?(path, &1) or Forge.Path.contains?(&1, path)))
  end

  defp source_files_in(dir, excluded) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn
          "." <> _ ->
            []

          entry ->
            path = Path.join(dir, entry)

            if MapSet.member?(excluded, path),
              do: [],
              else: source_files_in(path, excluded)
        end)

      {:error, _} ->
        if String.ends_with?(dir, @indexable_extensions), do: [dir], else: []
    end
  end

  defp application_beams(build_path, apps) do
    apps
    |> Enum.uniq()
    |> Enum.flat_map(fn app ->
      [build_path, "lib", Atom.to_string(app), "ebin", "*.beam"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.map(&{&1, app})
    end)
  end

  defp configured_build_root(root, info) do
    case info.project_config[:deps_build_path] do
      path when is_binary(path) -> Path.expand(Path.dirname(path), root)
      nil -> Path.expand(info.build_root || info.project_config[:build_path] || "_build", root)
    end
  end

  defp configured_dependencies(root, info, configuration, seen) do
    if root in seen do
      {[], []}
    else
      seen = [root | seen]

      dependencies =
        info.config
        |> Keyword.get(:deps, [])
        |> Enum.flat_map(&dependency(&1, info.env, info.target))

      apps =
        for {app, opts} <- dependencies,
            app = Keyword.get(opts, :app, app),
            is_atom(app) and app != false,
            do: app

      roots =
        for {_, opts} <- dependencies,
            path = opts[:path],
            is_binary(path),
            do: Path.expand(path, root)

      Enum.reduce(roots, {apps, roots}, fn path, {apps, roots} ->
        project = Project.new(Document.Path.to_uri(path))

        project = %{
          project
          | mix_exs_uri: Document.Path.to_uri(Path.join(path, "mix.exs")),
            kind: :mix
        }

        case configuration.(project) do
          {:ok, child_info} ->
            {child_apps, child_roots} =
              configured_dependencies(path, child_info, configuration, seen)

            {Enum.uniq(apps ++ child_apps), Enum.uniq(roots ++ child_roots)}

          {:error, _} ->
            {apps, roots}
        end
      end)
    end
  end

  defp dependency({app, opts}, env, target) when is_atom(app) and is_list(opts),
    do: active_dependency(app, opts, env, target)

  defp dependency({app, _requirement, opts}, env, target) when is_atom(app) and is_list(opts),
    do: active_dependency(app, opts, env, target)

  defp dependency({app, _requirement}, _env, _target) when is_atom(app), do: [{app, []}]
  defp dependency(_, _, _), do: []

  defp active_dependency(app, opts, env, target) do
    environments = List.wrap(opts[:only])
    targets = List.wrap(opts[:targets])

    if (environments == [] or env in environments) and (targets == [] or target in targets),
      do: [{app, opts}],
      else: []
  end
end
