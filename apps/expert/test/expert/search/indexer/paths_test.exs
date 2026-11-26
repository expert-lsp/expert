defmodule Expert.Search.Indexer.PathsTest do
  use ExUnit.Case, async: false
  use Patch

  alias Expert.EngineApi
  alias Expert.Search.Indexer.Paths
  alias Forge.Project

  setup do
    patch(EngineApi, :project_configuration, fn _engine_project, configured_project ->
      Engine.Mix.project_configuration(configured_project)
    end)

    :ok
  end

  defp source_paths(project), do: Paths.for_project(project).source_paths

  if Forge.OS.os_family() == :unix do
    @tag :tmp_dir
    test "uses the physical Mix root for both local and engine indexing", %{tmp_dir: root} do
      physical = Path.join(root, "real/linked")
      workspace = Path.join(root, "link/linked")
      write_mix_project!(physical, "Linked.MixProject", ~s([app: :linked, version: "0.1.0"]))
      File.ln_s!("real", Path.join(root, "link"))
      project = workspace |> Forge.Document.Path.to_uri() |> Project.new()

      for paths <- [Paths.from_disk(project), Paths.for_project(project)] do
        assert paths.root_mapping == {physical, workspace}
        assert Paths.workspace_path(workspace, paths.root_mapping) == workspace
        assert Paths.workspace_path(root, paths.root_mapping) == root
      end
    end
  end

  describe "for_project/1" do
    @tag :tmp_dir
    test "discovers files locally from configuration without executing project code", %{
      tmp_dir: root
    } do
      with_env("MIX_BUILD_ROOT", Path.join(root, "manager_build"))
      with_env("MIX_BUILD_PATH", Path.join(root, "manager_build/dev"))
      project = root |> Forge.Document.Path.to_uri() |> Project.bare()
      project = %{project | kind: :mix}
      build = Path.join(root, ".expert/build/target/test")
      source = native_join([root, "lib", "source.ex"])
      generated = Path.join(root, "target_build/generated.ex")
      dependency_source = Path.join(root, "vendor/lib/dependency.ex")
      project_beam = Path.join([build, "lib", "example", "ebin", "Example.beam"])
      dependency_beam = Path.join([build, "lib", "active", "ebin", "Active.beam"])
      inactive_beam = Path.join([build, "lib", "inactive", "ebin", "Inactive.beam"])
      disabled_beam = Path.join([build, "lib", "disabled", "ebin", "Disabled.beam"])

      for path <- [
            source,
            generated,
            dependency_source,
            project_beam,
            dependency_beam,
            inactive_beam,
            disabled_beam
          ],
          do: write_file!(path, "fixture")

      info = %{
        root_path: root,
        config: [
          app: :example,
          deps: [
            {:active, "*", only: :prod, targets: :board},
            {:inactive, "*", only: :dev},
            {:disabled, "*", app: false}
          ]
        ],
        project_config: [build_path: "ignored_configured_build"],
        build_path: build,
        deps_path: Path.join(root, "vendor"),
        apps_paths: nil,
        elixirc_paths: {:ok, [Path.join(root, "lib")]},
        dependency_apps: {:error, :unavailable},
        env: :prod,
        target: :board,
        build_root: "target_build"
      }

      patch(EngineApi, :call, fn _, _, _, _ ->
        flunk("Discovery must not run through engine RPC")
      end)

      cwd = File.cwd!()
      paths = Paths.for_project(project, fn ^project -> {:ok, info} end)
      assert paths.root_mapping == nil
      assert paths.source_paths == [source]

      assert Enum.sort(paths.beam_paths) ==
               Enum.sort([project_beam, dependency_beam])

      assert paths.applications[Path.dirname(project_beam)] == :example
      assert File.cwd!() == cwd
      assert System.get_env("MIX_BUILD_PATH") == Path.join(root, "manager_build/dev")

      added = native_join([root, "lib", "added.ex"])
      write_file!(added, "fixture")
      updated = Paths.for_project(project, fn ^project -> {:ok, info} end)
      assert Enum.sort(updated.source_paths) == Enum.sort([source, added])
    end

    @tag :tmp_dir
    test "bare discovery needs no engine configuration", %{tmp_dir: root} do
      source = native_join([root, "deps", "source.ex"])
      write_file!(source, "defmodule BareDependency, do: :ok")
      project = root |> Forge.Document.Path.to_uri() |> Project.bare()
      paths = Paths.for_project(project, fn _ -> flunk("Bare discovery must be local") end)
      assert paths.source_paths == [source]
      assert paths.beam_paths == []
    end

    @tag :tmp_dir
    test "skips files the project's git repository ignores", %{tmp_dir: root} do
      git_init!(root, "tmp/\n*.generated.ex\n")
      source = native_join([root, "lib", "source.ex"])
      ignored_directory_file = native_join([root, "tmp", "scratch.ex"])
      ignored_file = native_join([root, "lib", "schema.generated.ex"])
      write_file!(source, "fixture")
      write_file!(ignored_directory_file, "fixture")
      write_file!(ignored_file, "fixture")
      project = root |> Forge.Document.Path.to_uri() |> Project.bare()
      paths = Paths.for_project(project, fn _ -> flunk("Bare discovery must be local") end)
      assert paths.source_paths == [source]
    end

    @tag :tmp_dir
    test "skips ignored files when git prints to stderr", %{tmp_dir: root} do
      git_init!(root, "tmp/\n")
      with_env("GIT_TRACE", "1")
      source = native_join([root, "lib", "source.ex"])
      ignored_file = native_join([root, "tmp", "scratch.ex"])
      write_file!(source, "fixture")
      write_file!(ignored_file, "fixture")
      project = root |> Forge.Document.Path.to_uri() |> Project.bare()
      assert source_paths(project) == [source]
    end

    @tag :tmp_dir
    test "indexes ignored files that Mix compiles", %{tmp_dir: root} do
      git_init!(root, "tmp/\n*.generated.ex\n")

      write_mix_project!(
        root,
        "IgnoredCompiledIndexerTest.MixProject",
        ~s([app: :ignored_compiled_indexer_test, version: "0.1.0"])
      )

      generated = native_join([root, "lib", "schema.generated.ex"])
      scratch = native_join([root, "tmp", "scratch.ex"])
      write_file!(generated, "fixture")
      write_file!(scratch, "fixture")
      project = root |> Forge.Document.Path.to_uri() |> Project.new()
      paths = source_paths(project)
      assert generated in paths
      refute scratch in paths
    end

    @tag :tmp_dir
    test "indexes ignored files that an umbrella app compiles", %{tmp_dir: root} do
      git_init!(root, "gen/\ntmp/\n")
      app_root = native_join([root, "apps", "child"])
      write_mix_project!(root, "IgnoredCompiledUmbrellaTest.MixProject", ~s([apps_path: "apps"]))

      write_mix_project!(
        app_root,
        "IgnoredCompiledUmbrellaTest.Child.MixProject",
        ~s([app: :ignored_compiled_umbrella_child, version: "0.1.0", elixirc_paths: ["lib", "gen"]])
      )

      generated = native_join([app_root, "gen", "schema.ex"])
      scratch = native_join([app_root, "tmp", "scratch.ex"])
      write_file!(generated, "fixture")
      write_file!(scratch, "fixture")
      project = root |> Forge.Document.Path.to_uri() |> Project.new()
      paths = source_paths(project)
      assert generated in paths
      refute scratch in paths
    end

    @tag :tmp_dir
    test "indexes an umbrella when one of its apps has a failing mix.exs", %{tmp_dir: root} do
      build = Path.join([root, ".expert", "build", "dev"])
      with_env("MIX_BUILD_PATH", build)
      git_init!(root, "*.generated.ex\n")
      app_root = native_join([root, "apps", "sound"])
      write_mix_project!(root, "FailingUmbrellaAppTest.MixProject", ~s([apps_path: "apps"]))

      write_mix_project!(
        app_root,
        "FailingUmbrellaAppTest.Sound.MixProject",
        ~s([app: :sound, version: "0.1.0"])
      )

      write_mix_project!(
        native_join([root, "apps", "failing"]),
        "FailingUmbrellaAppTest.Failing.MixProject",
        ~s(raise "failing mix.exs")
      )

      generated = native_join([app_root, "lib", "schema.generated.ex"])
      beam = Path.join([build, "lib", "sound", "ebin", "Elixir.Sound.beam"])
      write_file!(generated, "fixture")
      write_file!(beam, "fixture")
      project = root |> Forge.Document.Path.to_uri() |> Project.new()
      paths = Paths.for_project(project)
      assert generated in paths.source_paths
      assert paths.beam_paths == [beam]
    end

    @tag :tmp_dir
    test "indexes a project inside a directory its repository ignores", %{tmp_dir: tmp_dir} do
      git_init!(tmp_dir, "scratch/\n")
      root = native_join([tmp_dir, "scratch"])
      source = native_join([root, "lib", "source.ex"])
      write_file!(source, "fixture")
      project = root |> Forge.Document.Path.to_uri() |> Project.bare()
      paths = Paths.for_project(project, fn _ -> flunk("Bare discovery must be local") end)
      assert paths.source_paths == [source]
    end

    @tag :tmp_dir
    test "a script project has its script and the beams of the engine's build", %{tmp_dir: root} do
      script = write_file!(Path.join(root, "fetch.exs"), "Mix.install([:req])")
      write_file!(Path.join(root, "other.exs"), "IO.puts(1)")
      project = script |> Forge.Document.Path.to_uri() |> Project.script({1, "[[:req]]"})
      build_path = Path.join(root, "build")

      beam = Path.join([build_path, "lib", "req", "ebin", "Elixir.Req.beam"])
      write_file!(beam, "fixture")

      paths =
        Paths.for_project(project, fn ^project ->
          {:ok, %{build_path: build_path, dependency_apps: [:req]}}
        end)

      assert paths.source_paths == [script]
      assert paths.beam_paths == [beam]
      assert paths.applications == %{Path.dirname(beam) => :req}
    end

    @tag :tmp_dir
    test "a script project has only its script before its engine starts", %{tmp_dir: root} do
      script = write_file!(Path.join(root, "fetch.exs"), "Mix.install([:req])")
      project = script |> Forge.Document.Path.to_uri() |> Project.script({1, "[[:req]]"})

      assert Paths.from_disk(project) == %Paths{source_paths: [script]}
    end

    @tag :tmp_dir
    test "does not include project-local default build files", %{tmp_dir: tmp_dir} do
      with_env("MIX_BUILD_PATH", native_join([tmp_dir, ".expert", "build", "dev"]))

      source_file = native_join([tmp_dir, "lib", "source_file.ex"])
      build_file = mix_build_file!(tmp_dir, "generated.ex")

      write_mix_project!(
        tmp_dir,
        "DefaultBuildPathIndexerTest.MixProject",
        ~s([app: :default_build_path_indexer_test, version: "0.1.0"])
      )

      write_file!(source_file, "defmodule SourceFile do end")
      write_file!(build_file, "defmodule GeneratedBuildFile do end")

      project = tmp_dir |> Forge.Document.Path.to_uri() |> Project.new()

      assert source_file in source_paths(project)
      refute build_file in source_paths(project)
    end

    @tag :tmp_dir
    test "does not include files under a configured build path", %{tmp_dir: tmp_dir} do
      with_env("MIX_BUILD_PATH", native_join([tmp_dir, ".expert", "build", "dev"]))

      source_file = native_join([tmp_dir, "lib", "source_file.ex"])
      build_file = mix_build_file!(tmp_dir, "generated.ex", build_path: "custom_build")

      write_mix_project!(
        tmp_dir,
        "ConfiguredBuildPathIndexerTest.MixProject",
        ~s([app: :configured_build_path_indexer_test, version: "0.1.0", build_path: "custom_build"])
      )

      write_file!(source_file, "defmodule SourceFile do end")
      write_file!(build_file, "defmodule GeneratedBuildFile do end")

      project = tmp_dir |> Forge.Document.Path.to_uri() |> Project.new()

      assert source_file in source_paths(project)
      refute build_file in source_paths(project)
    end

    @tag :tmp_dir
    test "does not include project-local default deps files", %{tmp_dir: tmp_dir} do
      source_file = native_join([tmp_dir, "lib", "source_file.ex"])
      deps_file = native_join([tmp_dir, "deps", "dependency", "lib", "dependency.ex"])

      write_mix_project!(
        tmp_dir,
        "DefaultDepsPathIndexerTest.MixProject",
        ~s([app: :default_deps_path_indexer_test, version: "0.1.0"])
      )

      write_file!(source_file, "defmodule SourceFile do end")
      write_file!(deps_file, "defmodule Dependency do end")

      project = tmp_dir |> Forge.Document.Path.to_uri() |> Project.new()

      assert source_file in source_paths(project)
      refute deps_file in source_paths(project)
    end

    @tag :tmp_dir
    test "does not include files under a configured deps path", %{tmp_dir: tmp_dir} do
      source_file = native_join([tmp_dir, "lib", "source_file.ex"])
      deps_file = native_join([tmp_dir, "custom_deps", "dependency", "lib", "dependency.ex"])

      write_mix_project!(
        tmp_dir,
        "ConfiguredDepsPathIndexerTest.MixProject",
        ~s([app: :configured_deps_path_indexer_test, version: "0.1.0", deps_path: "custom_deps"])
      )

      write_file!(source_file, "defmodule SourceFile do end")
      write_file!(deps_file, "defmodule Dependency do end")

      project = tmp_dir |> Forge.Document.Path.to_uri() |> Project.new()

      assert source_file in source_paths(project)
      refute deps_file in source_paths(project)
    end

    @tag :tmp_dir
    test "does not include files under MIX_BUILD_ROOT", %{tmp_dir: tmp_dir} do
      build_root = native_join([tmp_dir, "custom_build_root"])
      with_env("MIX_BUILD_ROOT", build_root)
      with_env("MIX_BUILD_PATH", native_join([tmp_dir, ".expert", "build", "dev"]))

      source_file = native_join([tmp_dir, "lib", "source_file.ex"])
      build_file = native_join([build_root, "generated.ex"])

      write_mix_project!(
        tmp_dir,
        "MixBuildRootIndexerTest.MixProject",
        ~s([app: :mix_build_root_indexer_test, version: "0.1.0"])
      )

      write_file!(source_file, "defmodule SourceFile do end")
      write_file!(build_file, "defmodule GeneratedBuildFile do end")

      project = tmp_dir |> Forge.Document.Path.to_uri() |> Project.new()

      assert source_file in source_paths(project)
      refute build_file in source_paths(project)
    end

    @tag :tmp_dir
    test "does not include active path dependency source files", %{tmp_dir: tmp_dir} do
      app_root = native_join([tmp_dir, "app"])
      dep_root = native_join([tmp_dir, "dep"])
      app_file = native_join([app_root, "lib", "app_module.ex"])
      dep_file = native_join([dep_root, "lib", "dep_module.ex"])

      write_mix_project!(
        app_root,
        "PathDependencyPathsTest.MixProject",
        ~s([app: :path_dependency_paths_test, version: "0.1.0", deps: [{:dep, path: "../dep"}]])
      )

      write_mix_project!(
        dep_root,
        "PathDependencyPathsTest.DepMixProject",
        ~s([app: :dep, version: "0.1.0"])
      )

      write_file!(app_file, "defmodule AppModule do end")
      write_file!(dep_file, "defmodule DepModule do end")

      project = app_root |> Forge.Document.Path.to_uri() |> Project.new()

      patch(EngineApi, :project_configuration, fn ^project, configured_project ->
        Engine.Mix.project_configuration(configured_project)
      end)

      assert app_file in source_paths(project)
      refute dep_file in source_paths(project)
    end

    @tag :tmp_dir
    test "correctly filters files and excluded directories with unicode names", %{tmp_dir: root} do
      unicode_source = native_join([root, "mã_nguồn", "chính.ex"])
      excluded_dir = native_join([root, "thư_mục_bỏ_qua"])
      excluded_file = native_join([excluded_dir, "phụ.ex"])
      sibling_dir = native_join([root, "thư_mục_bỏ_qua_mới"])
      sibling_file = native_join([sibling_dir, "giữ_lại.ex"])

      for path <- [unicode_source, excluded_file, sibling_file] do
        write_file!(path, "defmodule Sample, do: :ok")
      end

      info = %{
        root_path: root,
        config: [app: :unicode_app],
        project_config: [],
        build_root: "_build",
        build_path: native_join([root, "_build"]),
        deps_path: excluded_dir,
        apps_paths: nil,
        elixirc_paths: {:ok, [native_join([root, "lib"])]},
        dependency_apps: {:ok, []}
      }

      project = root |> Forge.Document.Path.to_uri() |> Project.bare()
      project = %{project | kind: :mix}
      paths = Paths.for_project(project, fn ^project -> {:ok, info} end)

      assert unicode_source in paths.source_paths
      assert sibling_file in paths.source_paths
      refute excluded_file in paths.source_paths
    end

    @tag :tmp_dir
    test "from_disk uses the configured build output", %{tmp_dir: tmp_dir} do
      source_file = native_join([tmp_dir, "lib", "source_file.ex"])

      beam_file =
        Path.join([
          tmp_dir,
          "custom_build",
          "dev",
          "lib",
          "beam_only",
          "ebin",
          "Elixir.SourceFile.beam"
        ])

      write_mix_project!(
        tmp_dir,
        "BeamOnlyPathsTest.MixProject",
        ~s([app: :beam_only, version: "0.1.0", build_path: "custom_build"])
      )

      write_file!(source_file, "defmodule SourceFile do end")
      write_file!(beam_file, "fixture")

      project = tmp_dir |> Forge.Document.Path.to_uri() |> Project.new()
      paths = Paths.from_disk(project)

      assert source_file in paths.source_paths
      assert paths.beam_paths == [beam_file]
      assert paths.applications[Path.dirname(beam_file)] == :beam_only
    end
  end

  defp with_env(name, value) do
    original = System.fetch_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      case original do
        {:ok, value} -> System.put_env(name, value)
        :error -> System.delete_env(name)
      end
    end)
  end

  defp write_file!(path, contents) do
    path = Forge.Path.native(path)

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end

  defp git_init!(root, gitignore) do
    File.mkdir_p!(root)
    {_output, 0} = System.cmd("git", ["init", "--quiet"], cd: root)
    write_file!(Path.join(root, ".gitignore"), gitignore)
  end

  defp native_join(path_segments) do
    path_segments
    |> Path.join()
    |> Forge.Path.native()
  end

  defp write_mix_project!(root, module_name, project_config) do
    write_file!(Path.join(root, "mix.exs"), """
    defmodule #{module_name} do
      use Mix.Project

      def project do
        #{project_config}
      end
    end
    """)
  end

  defp mix_build_file!(root, relative_path, config \\ []) do
    build_root =
      File.cd!(root, fn ->
        config
        |> Keyword.put_new(:build_per_environment, true)
        |> Mix.Project.build_path()
        |> Path.dirname()
      end)

    [build_root | List.wrap(relative_path)]
    |> Path.join()
    |> Forge.Path.native()
  end
end
