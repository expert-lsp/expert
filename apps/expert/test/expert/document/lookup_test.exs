defmodule Expert.Document.LookupTest do
  use ExUnit.Case, async: false

  import Forge.Test.Fixtures

  alias Expert.Document.Context
  alias Expert.Document.Lookup
  alias Expert.Project.Store
  alias Expert.Workspace
  alias Forge.Document
  alias Forge.Project

  defp make_document(path) do
    %Document{
      uri: Document.Path.to_uri(path),
      path: path,
      version: 1,
      lines: nil
    }
  end

  setup do
    start_supervised!({Store, []})
    start_supervised!(Document.Store)

    project_root = fixtures_path() |> Path.join("workspace_folders")

    [project_root]
    |> Workspace.new()
    |> Workspace.set_workspace()

    on_exit(fn ->
      Workspace.set_workspace(nil)
    end)

    project_a =
      project_root
      |> Path.join("main")
      |> Document.Path.to_uri()
      |> Project.new()

    project_b =
      project_root
      |> Path.join("secondary")
      |> Document.Path.to_uri()
      |> Project.new()

    Store.set_projects([project_a, project_b])

    [project_a: project_a, project_b: project_b, project_root: project_root]
  end

  defp with_workspace(workspace, fun) do
    previous_workspace = Workspace.get_workspace()
    Workspace.set_workspace(workspace)

    try do
      fun.()
    after
      Workspace.set_workspace(previous_workspace)
    end
  end

  describe "resolve/2 project selection" do
    test "returns the closest project when URI is in a nested subproject" do
      root_path = Path.join(fixtures_path(), "nested_projects")
      subproject_path = Path.join(root_path, "subproject")

      root_project = root_path |> Document.Path.to_uri() |> Project.new()
      subproject = subproject_path |> Document.Path.to_uri() |> Project.new()
      uri = Document.Path.to_uri(Path.join(subproject_path, "lib/subproject.ex"))

      ctx = Lookup.resolve(uri, [root_project, subproject])

      assert %Context{project: %Project{} = project} = ctx
      assert project.root_uri == subproject.root_uri
    end

    test "returns the closest project regardless of list order" do
      root_path = Path.join(fixtures_path(), "nested_projects")
      subproject_path = Path.join(root_path, "subproject")

      root_project = root_path |> Document.Path.to_uri() |> Project.new()
      subproject = subproject_path |> Document.Path.to_uri() |> Project.new()
      uri = Document.Path.to_uri(Path.join(subproject_path, "lib/subproject.ex"))

      ctx = Lookup.resolve(uri, [subproject, root_project])

      assert %Context{project: %Project{} = project} = ctx
      assert project.root_uri == subproject.root_uri
    end

    test "returns the root project when URI is outside subproject" do
      root_path = Path.join(fixtures_path(), "nested_projects")
      subproject_path = Path.join(root_path, "subproject")

      root_project = root_path |> Document.Path.to_uri() |> Project.new()
      subproject = subproject_path |> Document.Path.to_uri() |> Project.new()
      uri = Document.Path.to_uri(Path.join(root_path, "lib/nested_projects.ex"))

      ctx = Lookup.resolve(uri, [root_project, subproject])

      assert %Context{project: %Project{} = project} = ctx
      assert project.root_uri == root_project.root_uri
    end

    test "returns bare project when no projects contain an Elixir URI" do
      uri = Document.Path.to_uri("/some/other/path/file.ex")

      ctx = Lookup.resolve(uri, [])

      assert %Context{project: %Project{kind: :bare}} = ctx
    end

    test "returns closest project for a document" do
      root_path = Path.join(fixtures_path(), "nested_projects")
      subproject_path = Path.join(root_path, "subproject")

      root_project = root_path |> Document.Path.to_uri() |> Project.new()
      subproject = subproject_path |> Document.Path.to_uri() |> Project.new()
      document = make_document(Path.join(subproject_path, "lib/subproject.ex"))

      ctx = Lookup.resolve(document, [root_project, subproject])

      assert %Context{project: %Project{} = project} = ctx
      assert project.root_uri == subproject.root_uri
    end
  end

  describe "resolve/2 with URI" do
    test "returns context with project when project is active", %{
      project_a: project_a,
      project_root: root
    } do
      Store.transition(project_a, :ready)
      uri = Document.Path.to_uri(Path.join([root, "main", "lib", "main.ex"]))
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{uri: ^uri, project: %Project{}} = ctx
      assert ctx.project.root_uri == project_a.root_uri
    end

    test "returns context with project when project exists but is pending", %{
      project_a: project_a,
      project_root: root
    } do
      uri = Document.Path.to_uri(Path.join([root, "main", "lib", "main.ex"]))
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{uri: ^uri, project: %Project{}} = ctx
      assert ctx.project.root_uri == project_a.root_uri
    end

    test "returns context with project when project is blocked", %{
      project_a: project_a,
      project_root: root
    } do
      Store.transition(project_a, :blocked)
      uri = Document.Path.to_uri(Path.join([root, "main", "lib", "main.ex"]))
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{uri: ^uri, project: %Project{}} = ctx
    end

    test "returns bare project for .ex file outside any project" do
      uri = "file:///tmp/standalone_script.ex"
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{uri: ^uri, project: %Project{kind: :bare}} = ctx
    end

    test "returns bare project for .exs file outside any project" do
      uri = "file:///tmp/standalone_script.exs"
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{uri: ^uri, project: %Project{kind: :bare}} = ctx
    end

    test "returns bare project for non-elixir file outside any project" do
      uri = "file:///tmp/readme.md"
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{uri: ^uri, project: %Project{kind: :bare}} = ctx
    end

    test "populates document from store when available", %{
      project_a: project_a,
      project_root: root
    } do
      Store.transition(project_a, :ready)
      uri = Document.Path.to_uri(Path.join([root, "main", "lib", "main.ex"]))

      Document.Store.open(uri, "defmodule Main do\nend\n", 1, "elixir")
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{document: %Document{}} = ctx
      assert ctx.document.uri == uri

      Document.Store.close(uri)
    end

    test "loads the document when it is not already in the store", %{
      project_a: project_a,
      project_root: root
    } do
      Store.transition(project_a, :ready)
      uri = Document.Path.to_uri(Path.join([root, "main", "lib", "main.ex"]))
      projects = Store.projects()

      ctx = Lookup.resolve(uri, projects)

      assert %Context{document: %Document{uri: ^uri}} = ctx

      assert :ok = Document.Store.close(uri)
    end
  end

  describe "discover_script_project/1" do
    @describetag :tmp_dir

    defp script_analysis(directory, name, text) do
      path = Path.join(directory, name)
      File.write!(path, text)

      path
      |> Document.Path.to_uri()
      |> Document.new(text, 1)
      |> Forge.Ast.analyze()
    end

    test "returns a script project with the arguments of the call as written", %{tmp_dir: tmp_dir} do
      analysis =
        script_analysis(tmp_dir, "fetch.exs", """
        IO.puts("start")
        Mix.install([:jason, {:req, "~> 0.5"}], config: [req: [key: "a \\"b\\""]])
        """)

      with_workspace(Workspace.new([tmp_dir]), fn ->
        assert %Project{kind: :script} = project = Lookup.discover_script_project(analysis)
        assert project.root_uri == analysis.document.uri

        assert project.mix_install ==
                 {2, ~S|[[:jason, {:req, "~> 0.5"}], [config: [req: [key: "a \"b\""]]]]|}
      end)
    end

    test "returns the same arguments however the call is formatted", %{tmp_dir: tmp_dir} do
      with_workspace(Workspace.new([tmp_dir]), fn ->
        one_line = script_analysis(tmp_dir, "fetch.exs", "Mix.install([:jason])\n")

        many_lines =
          script_analysis(tmp_dir, "fetch.exs", "# setup\nMix.install([\n  :jason\n])\n")

        assert %Project{mix_install: {1, arguments}} = Lookup.discover_script_project(one_line)
        assert %Project{mix_install: {2, ^arguments}} = Lookup.discover_script_project(many_lines)
      end)
    end

    test "considers an .ex file outside any Mix project", %{tmp_dir: tmp_dir} do
      analysis = script_analysis(tmp_dir, "fetch.ex", "Mix.install([:jason])\n")

      with_workspace(Workspace.new([tmp_dir]), fn ->
        assert %Project{kind: :script} = Lookup.discover_script_project(analysis)
      end)
    end

    test "considers only .exs files inside a Mix project", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "mix.exs"), "")

      with_workspace(Workspace.new([tmp_dir]), fn ->
        script = script_analysis(tmp_dir, "fetch.exs", "Mix.install([:jason])\n")
        assert %Project{kind: :script} = Lookup.discover_script_project(script)

        module = script_analysis(tmp_dir, "fetch.ex", "Mix.install([:jason])\n")
        assert Lookup.discover_script_project(module) == nil
      end)
    end

    test "returns nil when an argument is not a literal", %{tmp_dir: tmp_dir} do
      analysis =
        script_analysis(tmp_dir, "fetch.exs", """
        deps = [:jason]
        Mix.install(deps)
        """)

      with_workspace(Workspace.new([tmp_dir]), fn ->
        assert Lookup.discover_script_project(analysis) == nil
      end)
    end

    test "returns nil when the call is not at the top level", %{tmp_dir: tmp_dir} do
      analysis =
        script_analysis(tmp_dir, "fetch.exs", """
        defmodule Setup do
          def run, do: Mix.install([:jason])
        end
        """)

      with_workspace(Workspace.new([tmp_dir]), fn ->
        assert Lookup.discover_script_project(analysis) == nil
      end)
    end
  end

  describe "a tracked script project" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      script_path = Path.join(tmp_dir, "fetch.exs")
      File.write!(script_path, "Mix.install([:jason])\n")

      directory = tmp_dir |> Document.Path.to_uri() |> Project.bare()
      script = script_path |> Document.Path.to_uri() |> Project.script({1, "[[:jason]]"})

      [
        script_path: script_path,
        projects: [directory, script],
        directory: directory,
        script: script
      ]
    end

    test "owns the script", %{script_path: script_path, projects: projects, script: script} do
      assert Lookup.resolve(make_document(script_path), projects).project == script
      assert Lookup.resolve(make_document(script_path), Enum.reverse(projects)).project == script
    end

    test "does not own the other files next to the script", %{
      tmp_dir: tmp_dir,
      projects: projects,
      directory: directory
    } do
      other = make_document(Path.join(tmp_dir, "other.exs"))

      assert Lookup.resolve(other, projects).project == directory
      assert Lookup.resolve(other, Enum.reverse(projects)).project == directory
    end

    test "leaves formatting the script to the project that contains it", %{
      script_path: script_path,
      projects: projects,
      directory: directory
    } do
      uri = Document.Path.to_uri(script_path)
      :ok = Document.Store.open(uri, "Mix.install([:jason])\n", 1, "elixir")

      request = %GenLSP.Requests.TextDocumentFormatting{
        id: 1,
        params: %GenLSP.Structures.DocumentFormattingParams{
          text_document: %GenLSP.Structures.TextDocumentIdentifier{uri: uri},
          options: %GenLSP.Structures.FormattingOptions{tab_size: 2, insert_spaces: true}
        }
      }

      assert {:ok, %Context{project: ^directory}} = Lookup.resolve_from_request(request, projects)
    end
  end

  describe "find_project_root_uri/1" do
    test "returns nil for a document outside any project" do
      assert Lookup.find_project_root_uri("file:///tmp/orphan.ex") == nil
    end

    test "finds umbrella root for a file inside a sub-app" do
      umbrella_root = Path.join(fixtures_path(), "umbrella")

      file_uri =
        Document.Path.to_uri(
          Path.join([umbrella_root, "apps", "first", "lib", "umbrella", "first.ex"])
        )

      with_workspace(Workspace.new([umbrella_root]), fn ->
        assert Lookup.find_project_root_uri(file_uri) == Document.Path.to_uri(umbrella_root)
      end)
    end

    test "finds package project outside umbrella apps_path" do
      umbrella_root = Path.join(fixtures_path(), "umbrella")

      file_uri =
        Document.Path.to_uri(Path.join([umbrella_root, "packages", "search", "lib", "search.ex"]))

      with_workspace(Workspace.new([umbrella_root]), fn ->
        assert Lookup.find_project_root_uri(file_uri) ==
                 Document.Path.to_uri(Path.join([umbrella_root, "packages", "search"]))
      end)
    end

    test "finds umbrella root when apps_path is custom" do
      umbrella_root = Path.join(fixtures_path(), "umbrella_custom_apps_path")

      file_uri =
        Document.Path.to_uri(Path.join([umbrella_root, "packages", "first", "lib", "first.ex"]))

      with_workspace(Workspace.new([umbrella_root]), fn ->
        assert Lookup.find_project_root_uri(file_uri) == Document.Path.to_uri(umbrella_root)
      end)
    end

    test "finds normal project root for non-umbrella projects" do
      project_path = Path.join(fixtures_path(), "project")
      file_uri = Document.Path.to_uri(Path.join([project_path, "lib", "project.ex"]))

      with_workspace(Workspace.new([project_path]), fn ->
        assert Lookup.find_project_root_uri(file_uri) == Document.Path.to_uri(project_path)
      end)
    end

    test "resolves to the umbrella root even when the workspace folder is a sub-app" do
      umbrella_root = Path.join(fixtures_path(), "umbrella")
      sub_app_path = Path.join([umbrella_root, "apps", "first"])
      file_uri = Document.Path.to_uri(Path.join([sub_app_path, "lib", "umbrella", "first.ex"]))

      with_workspace(Workspace.new([sub_app_path]), fn ->
        assert Lookup.find_project_root_uri(file_uri) == Document.Path.to_uri(umbrella_root)
      end)
    end

    test "uses the containing workspace folder as boundary" do
      project_root = Path.join(fixtures_path(), "workspace_folders")
      main_path = Path.join(project_root, "main")
      secondary_path = Path.join(project_root, "secondary")

      file_uri = Document.Path.to_uri(Path.join([secondary_path, "lib", "secondary.ex"]))

      with_workspace(Workspace.new([main_path, secondary_path]), fn ->
        assert Lookup.find_project_root_uri(file_uri) == Document.Path.to_uri(secondary_path)
      end)
    end
  end

  describe "resolve/2 with Document" do
    test "returns context with project for document in active project", %{
      project_a: project_a,
      project_root: root
    } do
      Store.transition(project_a, :ready)
      path = Path.join([root, "main", "lib", "main.ex"])
      uri = Document.Path.to_uri(path)

      Document.Store.open(uri, "defmodule Main do\nend\n", 1, "elixir")
      {:ok, document} = Document.Store.fetch(uri)

      projects = Store.projects()
      ctx = Lookup.resolve(document, projects)

      assert %Context{document: %Document{}, project: %Project{}} = ctx
      assert ctx.project.root_uri == project_a.root_uri

      Document.Store.close(uri)
    end

    test "returns context with project for document in pending project", %{
      project_root: root
    } do
      path = Path.join([root, "main", "lib", "main.ex"])
      uri = Document.Path.to_uri(path)

      Document.Store.open(uri, "defmodule Main do\nend\n", 1, "elixir")
      {:ok, document} = Document.Store.fetch(uri)

      projects = Store.projects()
      ctx = Lookup.resolve(document, projects)

      assert %Context{project: %Project{}} = ctx

      Document.Store.close(uri)
    end

    test "returns bare project for document not in any project" do
      uri = "file:///tmp/orphan.ex"
      document = %Document{uri: uri, path: "/tmp/orphan.ex"}

      ctx = Lookup.resolve(document, Store.projects())

      assert %Context{project: %Project{kind: :bare}} = ctx
    end
  end

  describe "resolve_from_request/2" do
    test "loads a document for a params struct with text_document.uri", %{
      project_a: project_a,
      project_root: root
    } do
      Store.transition(project_a, :ready)
      uri = Document.Path.to_uri(Path.join([root, "main", "lib", "main.ex"]))

      params = %{text_document: %{uri: uri}}

      assert {:ok, ctx} = Lookup.resolve_from_request(params, Store.projects())

      assert %Context{uri: ^uri} = ctx
      assert %Document{uri: ^uri} = ctx.document
      assert ctx.project.root_uri == project_a.root_uri

      assert :ok = Document.Store.close(uri)
    end

    test "returns an error when the request document cannot be loaded" do
      params = %{text_document: %{uri: "file:///tmp/does-not-exist.ex"}}

      assert {:error, :document_not_found} = Lookup.resolve_from_request(params, Store.projects())
    end
  end
end
