defmodule Engine.MixReloadTest do
  use ExUnit.Case, async: false
  use Patch

  import Expert.Test.MixReloadSupport
  import Forge.EngineApi.Messages

  alias Expert.EngineApi
  alias Forge.Document
  alias Forge.Project

  @moduletag :tmp_dir

  setup :with_engine_services

  test "a saved root changes the version and compiles the new elixirc_paths", %{root: root} do
    write(
      root,
      "extra/added.ex",
      "defmodule SavedReload.Added do\n def value, do: :new_path\nend"
    )

    context = start_project(root)
    project = context.project
    assert [] = initial_build(context)
    assert config(project)[:version] == "0.1.0"
    refute EngineApi.call(project, Code, :ensure_loaded?, [SavedReload.Added])

    assert [] =
             save(context, Project.mix_exs_path(project), mix_source("0.2.0", ["lib", "extra"]))

    assert config(project)[:version] == "0.2.0"
    assert config(project)[:elixirc_paths] == ["lib", "extra"]
    assert eval(project, "Forge.Project.config(Engine.get_project())[:version]") == "0.2.0"
    assert EngineApi.call(project, SavedReload.Added, :value) == :new_path
  end

  test "unsaved Mix text does not execute project code", %{root: root} do
    context = start_project(root)
    project = context.project
    assert [] = initial_build(context)
    path = Project.mix_exs_path(project)
    uri = Document.Path.to_uri(path)
    original = File.read!(path)
    sentinel = Path.join(root, "executed")

    source = "File.write!(#{inspect(sentinel)}, \"ran\")\nexit(1)\n" <> mix_source("0.2.0")
    document = edit(path, source)
    :ok = EngineApi.call(project, Engine.Build, :force_compile_document, [document])

    assert_receive file_compiled(uri: ^uri, status: :success)
    assert_receive file_diagnostics(uri: ^uri, diagnostics: [])
    refute File.exists?(sentinel)
    assert File.read!(path) == original
    assert config(project)[:version] == "0.1.0"
    assert_same_processes(context)
  end

  test "a saved project error reports diagnostics and a corrected save recovers", %{root: root} do
    context = start_project(root)
    project = context.project
    assert [] = initial_build(context)
    path = Project.mix_exs_path(project)

    diagnostics = save(context, path, "foo()\n" <> mix_source(), :error)
    assert_diagnostic(diagnostics, path, "undefined function foo/0")
    assert_invalid(project)

    document = Document.new(Document.Path.to_uri(Path.join(root, "lib/example.ex")), "1", 1)
    :ok = EngineApi.call(project, Engine.Build, :force_compile_document, [document])
    assert_receive file_compiled(status: :error)
    refute_receive file_diagnostics()

    assert [] = save(context, path, mix_source("0.3.0"))
    assert config(project)[:version] == "0.3.0"

    assert %Project{kind: :mix, project_module: SavedReload.MixProject} =
             EngineApi.call(project, Engine, :get_project)
  end

  test "umbrella child errors use the child URI and saved child configuration takes effect", %{
    root: root
  } do
    child_source =
      mix_source()
      |> String.replace("SavedReload.MixProject", "SavedReload.Child.MixProject")
      |> String.replace("app: :saved_reload", "app: :reload_child, build_path: \"../../_build\"")

    child_path = write(root, "apps/reload_child/mix.exs", child_source)

    context =
      start_project(root, """
      defmodule SavedReload.Umbrella.MixProject do
        use Mix.Project
        def project, do: [apps_path: "apps", version: "0.1.0", deps: []]
      end
      """)

    project = context.project
    assert [] = initial_build(context)

    diagnostics =
      save(
        context,
        child_path,
        String.replace(child_source, "def project do", "def project do\n foo()"),
        :error
      )

    assert_diagnostic(diagnostics, child_path, "undefined function foo/0")

    write(
      root,
      "apps/reload_child/extra/added.ex",
      "defmodule SavedReload.ChildAdded do\n def value, do: :child\nend"
    )

    changed =
      child_source
      |> String.replace("0.1.0", "0.2.0")
      |> String.replace(~s(["lib"]), ~s(["lib", "extra"]))

    assert [] = save(context, child_path, changed)

    assert {:ok, "0.2.0"} =
             eval(project, """
             Engine.Mix.in_project(fn _ ->
               Mix.Project.in_project(:reload_child, "apps/reload_child", fn _ ->
                 Mix.Project.config()[:version]
               end)
             end)
             """)

    assert EngineApi.call(project, SavedReload.ChildAdded, :value) == :child
  end

  test "an invalid root at startup stays a Mix project and recovers on save", %{root: root} do
    context = start_project(root, "exit(1)\n")
    project = context.project
    path = Project.mix_exs_path(project)

    assert %Project{kind: :mix, project_module: nil} =
             EngineApi.call(project, Engine, :get_project)

    diagnostics = initial_build(context, :error)
    assert_diagnostic(diagnostics, path, "mix.exs compilation exited: 1")
    assert_invalid(project)

    assert [] = save(context, path, mix_source("0.4.0"))
    assert config(project)[:version] == "0.4.0"
  end

  test "a corrected save clears Mix diagnostics published to the editor", %{root: root} do
    Expert.Test.Protocol.TransportSupport.with_patched_transport()
    context = start_project(root)
    start_supervised!({Expert.Project.Diagnostics, context.project})
    assert [] = initial_build(context)
    path = Project.mix_exs_path(context.project)
    uri = Document.Path.to_uri(path)

    assert [_ | _] = save(context, path, "exit(1)", :error)

    assert_receive {:transport,
                    %GenLSP.Notifications.TextDocumentPublishDiagnostics{
                      params: %{
                        uri: ^uri,
                        diagnostics: [%{message: "mix.exs compilation exited: 1"}]
                      }
                    }}

    assert [] = save(context, path, mix_source())

    assert_receive {:transport,
                    %GenLSP.Notifications.TextDocumentPublishDiagnostics{
                      params: %{uri: ^uri, diagnostics: []}
                    }}
  end

  test "dependencies are fetched into the workspace at the locked revision", %{
    root: root,
    tmp_dir: tmp_dir
  } do
    {dependency, locked, _newer} = git_dependency(tmp_dir)
    lock = ~s(%{"dependency": {:git, #{inspect(dependency)}, "#{locked}", []}}\n)
    lockfile = write(root, "mix.lock", lock)
    context = start_project(root, mix_source_with_dependency(git: dependency))
    project = context.project

    assert [] = initial_build(context)

    assert EngineApi.call(project, Dependency, :value) == :locked
    assert File.dir?(Project.deps_path(project))
    assert File.read!(lockfile) == lock
    refute File.exists?(Path.join(root, "deps"))
  end

  test "a lock that mix.exs no longer accepts is resolved in the workspace", %{
    root: root,
    tmp_dir: tmp_dir
  } do
    {dependency, locked, newer} = git_dependency(tmp_dir)
    lock = ~s(%{"dependency": {:git, #{inspect(dependency)}, "#{locked}", []}}\n)
    lockfile = write(root, "mix.lock", lock)
    context = start_project(root, mix_source_with_dependency(git: dependency, ref: newer))
    project = context.project

    assert [] = initial_build(context)

    assert EngineApi.call(project, Dependency, :value) == :newer
    assert File.read!(lockfile) == lock
    refute File.exists?(Path.join(root, "deps"))
  end

  test "a change to the project's lockfile fetches the newly locked revision", %{
    root: root,
    tmp_dir: tmp_dir
  } do
    {dependency, locked, newer} = git_dependency(tmp_dir)
    lock = ~s(%{"dependency": {:git, #{inspect(dependency)}, "#{locked}", []}}\n)
    lockfile = write(root, "mix.lock", lock)
    context = start_project(root, mix_source_with_dependency(git: dependency))
    project = context.project
    assert [] = initial_build(context)

    File.write!(lockfile, String.replace(lock, locked, newer))

    EngineApi.broadcast(
      project,
      filesystem_event(
        project: project,
        uri: Document.Path.to_uri(lockfile),
        event_type: :changed
      )
    )

    assert [] = await_build(context, :success)
    assert File.read!(Project.workspace_path(project, "mix.lock")) =~ newer
  end

  test "a revision the project hasn't locked stays the same on the next fetch", %{
    root: root,
    tmp_dir: tmp_dir
  } do
    {dependency, _locked, newer} = git_dependency(tmp_dir)
    write(root, "mix.lock", "%{}\n")
    context = start_project(root, mix_source_with_dependency(git: dependency))
    project = context.project
    assert [] = initial_build(context)

    write(
      dependency,
      "lib/dependency.ex",
      "defmodule Dependency do\n def value, do: :newest\nend"
    )

    commit(dependency)

    assert :ok = EngineApi.call(project, Engine.Build, :clean_and_fetch_deps, [project])
    assert File.read!(Project.workspace_path(project, "mix.lock")) =~ newer
  end

  test "locations in a dependency point to the project's copy", %{root: root, tmp_dir: tmp_dir} do
    {dependency, _locked, _newer} = git_dependency(tmp_dir)
    context = start_project(root, mix_source_with_dependency(git: dependency))
    project = context.project
    document = open_dependent(root)
    assert [] = initial_build(context)

    source = File.read!(Path.join(dependency, "lib/dependency.ex"))
    uri = root |> write("deps/dependency/lib/dependency.ex", source) |> Document.Path.to_uri()
    behaviour = Document.Position.new(document, 2, 15)
    callback = Document.Position.new(document, 3, 8)
    call = Document.Position.new(document, 3, 28)

    assert {:ok, %Document.Location{uri: ^uri}} =
             EngineApi.declaration(project, document, callback)

    assert {:ok, %Document.Location{uri: ^uri}} = EngineApi.definition(project, document, call)

    assert {:ok, implementations} = EngineApi.implementation(project, document, behaviour)
    assert uri in Enum.map(implementations, & &1.uri)
  end

  test "a dependency the project hasn't fetched has no locations", %{root: root, tmp_dir: tmp_dir} do
    {dependency, _locked, _newer} = git_dependency(tmp_dir)
    context = start_project(root, mix_source_with_dependency(git: dependency))
    project = context.project
    document = open_dependent(root)
    assert [] = initial_build(context)

    behaviour = Document.Position.new(document, 2, 15)
    callback = Document.Position.new(document, 3, 8)
    call = Document.Position.new(document, 3, 28)

    assert {:ok, nil} = EngineApi.declaration(project, document, callback)
    assert {:ok, nil} = EngineApi.definition(project, document, call)

    assert {:ok, [implementation]} = EngineApi.implementation(project, document, behaviour)
    assert implementation.uri == document.uri
  end

  test "a build sends the extension settings of a saved root", %{root: root} do
    context = start_project(root)
    project = context.project
    EngineApi.register_listener(project, self(), [extension_projects()])
    assert [] = initial_build(context)
    assert_receive extension_projects(mix_projects: [%{app: "saved_reload", settings: settings}])
    assert settings == %{}

    source =
      project_source("Root", """
      app: :saved_reload, deps: [],
      expert: [extensions: [lint: false, credo: [did_change: false]]]
      """)

    assert [] = save(context, Project.mix_exs_path(project), source)
    assert_receive extension_projects(mix_projects: [%{app: "saved_reload", settings: settings}])
    assert settings == %{"lint" => false, "credo" => [did_change: false]}
  end

  test "a build sends the build path and the configuration of the project", %{root: root} do
    context = start_project(root)
    EngineApi.register_listener(context.project, self(), [extension_projects()])
    assert [] = initial_build(context)

    assert_receive extension_projects(build_path: build_path, config: config)
    assert File.dir?(Path.join(build_path, "lib/saved_reload/ebin"))
    assert config == [app: :saved_reload, version: "0.1.0", elixirc_paths: ["lib"], deps: []]
  end

  test "a build sends the dependencies of each umbrella child", %{root: root} do
    write(root, "lint/mix.exs", project_source("Lint", "app: :lint, deps: []"))

    linted_path =
      write(
        root,
        "apps/linted/mix.exs",
        project_source("Linted", """
        app: :linted, build_path: "../../_build", deps: [{:lint, path: "../../lint"}]
        """)
      )

    plain_path =
      write(
        root,
        "apps/plain/mix.exs",
        project_source("Plain", "app: :plain, build_path: \"../../_build\", deps: []")
      )

    context = start_project(root, project_source("Umbrella", "apps_path: \"apps\", deps: []"))
    EngineApi.register_listener(context.project, self(), [extension_projects()])
    assert [] = initial_build(context)

    assert_receive extension_projects(mix_projects: [root_project | children])
    assert root_project.app == nil
    assert root_project.path == Forge.Path.native(root)
    assert Enum.sort(root_project.dependencies) == ["lint", "linted", "plain"]

    assert [linted, plain] = Enum.sort_by(children, & &1.app)
    assert linted.path == Path.dirname(linted_path)
    assert Enum.sort(linted.dependencies) == ["lint", "linted"]
    assert plain.path == Path.dirname(plain_path)
    assert plain.dependencies == ["plain"]
  end

  test "the extension settings of an umbrella child replace those of the root", %{root: root} do
    write(
      root,
      "apps/linted/mix.exs",
      project_source("Linted", """
      app: :linted, build_path: "../../_build", deps: [],
      expert: [extensions: [lint: [did_save: false]]]
      """)
    )

    umbrella = """
    apps_path: "apps", deps: [], expert: [extensions: [lint: false, credo: false]]
    """

    context = start_project(root, project_source("Umbrella", umbrella))
    EngineApi.register_listener(context.project, self(), [extension_projects()])
    assert [] = initial_build(context)

    assert_receive extension_projects(mix_projects: [root_project, linted])
    assert root_project.settings == %{"lint" => false, "credo" => false}
    assert linted.settings == %{"lint" => [did_save: false], "credo" => false}
  end

  if Version.match?(System.version(), ">= 1.18.0") do
    test "a compile by another OS process reloads the changed module", %{root: root} do
      path = write(root, "lib/example.ex", "defmodule SavedReload.Example do\nend")
      context = start_project(root)
      project = context.project
      assert [] = initial_build(context)
      EngineApi.register_listener(project, self(), [module_updated()])
      File.write!(path, "defmodule SavedReload.Example do\n def added, do: :ok\nend")
      build_path = Path.join(Project.versioned_build_path(project), "test")

      port =
        Expert.Port.open_elixir(project,
          args: ["-S", "mix", "compile"],
          env: [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", build_path}]
        )

      assert_receive {^port, {:exit_status, 0}}, 15_000
      assert_receive module_updated(name: SavedReload.Example, functions: [added: 0])

      assert EngineApi.call(project, Kernel, :function_exported?, [
               SavedReload.Example,
               :added,
               0
             ])
    end
  end

  defp open_dependent(root) do
    source = """
    defmodule Dependent do
      @behaviour Dependency
      def run, do: Dependency.value()
    end
    """

    uri = root |> write("lib/dependent.ex", source) |> Document.Path.to_uri()

    :ok = Document.Store.open(uri, source, 1)
    Document.new(uri, source, 1)
  end

  defp mix_source_with_dependency(dependency) do
    String.replace(mix_source(), "deps: []", "deps: [{:dependency, #{inspect(dependency)}}]")
  end

  defp git_dependency(tmp_dir) do
    path = Path.join(tmp_dir, "dependency")

    write(path, "mix.exs", """
    defmodule Dependency.MixProject do
      use Mix.Project
      def project, do: [app: :dependency, version: "0.1.0"]
    end
    """)

    write(
      path,
      "lib/dependency.ex",
      "defmodule Dependency do\n @callback run() :: term()\n def value, do: :locked\nend"
    )

    git(path, ~w(init --quiet))
    locked = commit(path)

    write(
      path,
      "lib/dependency.ex",
      "defmodule Dependency do\n @callback run() :: term()\n def value, do: :newer\nend\n" <>
        "defmodule Dependency.Default do\n @behaviour Dependency\n def run, do: :ok\nend"
    )

    newer = commit(path)

    {path, locked, newer}
  end

  defp commit(path) do
    git(path, ~w(add .))
    git(path, ~w(-c user.name=expert -c user.email=expert@example.com commit --quiet -m change))
    String.trim(git(path, ~w(rev-parse HEAD)))
  end

  defp git(path, args) do
    {output, 0} = System.cmd("git", args, cd: path, stderr_to_stdout: true)
    output
  end

  defp project_source(name, options) do
    """
    defmodule SavedReload.#{name}.MixProject do
      use Mix.Project
      def project, do: [version: "0.1.0", #{options}]
    end
    """
  end
end
