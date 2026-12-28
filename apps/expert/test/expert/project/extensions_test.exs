defmodule Expert.Project.ExtensionsTest do
  use ExUnit.Case, async: false
  use Patch
  use Expert.Test.DispatchFake

  import Expert.Test.Protocol.TransportSupport
  import Forge.EngineApi.Messages
  import Forge.Test.Fixtures

  alias Expert.EngineApi
  alias Expert.Integrations.Extensions.Indexer
  alias Expert.Project.Extensions
  alias Expert.Test.DispatchFake
  alias Forge.Document
  alias Forge.Project
  alias GenLSP.Notifications.TextDocumentPublishDiagnostics

  setup do
    project = project()
    test_pid = self()
    DispatchFake.start()
    with_patched_transport()
    start_supervised!({Task.Supervisor, name: :expert_task_queue})
    start_supervised!(Document.Store)
    start_supervised!({Expert.Project.Store, []})
    Expert.Project.Store.add_projects([project])
    start_supervised!({Expert.Project.Diagnostics, project})

    lint = [registration("lint")]

    put_facets(%{
      "initialize" => [{"Elixir.Lint", "initialize", 1}],
      "shutdown" => [{"Elixir.Lint", "shutdown", 1}],
      "did_open" => lint,
      "did_change" => lint,
      "did_save" => lint,
      "did_close" => [registration("close")]
    })

    patch_handlers(fn function, request ->
      send(test_pid, {function, request})
      lint(function, request)
    end)

    start_supervised!({Extensions, project})
    {:ok, project: project}
  end

  describe "starting an extension" do
    test "initializes it with the projects that enable it", %{project: project} do
      root_path = Project.root_path(project)
      web_path = Path.join(root_path, "apps/web")

      build(project, [
        mix_project(project, app: nil),
        mix_project(project, app: "web", path: web_path),
        mix_project(project, app: "quiet", settings: %{"lint" => false}),
        mix_project(project, app: "plain", dependencies: [])
      ])

      assert_receive {:initialize, request}

      assert request == %{
               root_path: root_path,
               projects: [%{app: nil, path: root_path}, %{app: "web", path: web_path}]
             }
    end

    test "lints the documents that are open", %{project: project} do
      %{uri: uri, path: path} = open(project, "lib/open.ex", "TODO")
      root_path = Project.root_path(project)
      build(project, [mix_project(project)])

      assert_receive {:lint, request}

      assert request == %{
               facet: :did_open,
               uri: uri,
               path: path,
               language_id: "elixir",
               version: 0,
               source: "TODO",
               app: "project",
               app_path: root_path,
               root_path: root_path
             }

      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{uri: ^uri} = params}}
      assert [%{message: "found TODO", severity: 2, source: "lint"}] = params.diagnostics
    end

    test "leaves out the open documents of nested projects", %{project: project} do
      Expert.Project.Store.add_projects([project |> file_uri("lib") |> Project.new()])
      open(project, "lib/nested.ex", "")
      %{uri: uri} = open(project, "open.ex", "")
      build(project, [mix_project(project)])

      assert_receive {:lint, %{uri: ^uri}}
      refute_receive {:lint, _request}
    end

    test "skips the events of the documents that close while it initializes", %{project: project} do
      document = open(project, "lib/closed.ex", "")
      block_handler("initialize")
      build(project, [mix_project(project)])
      assert_receive {:initialize, _request, handler}
      :ok = Document.Store.close(document.uri)

      for facet <- [:did_change, :did_save, :did_close],
          do: Extensions.notify(project, facet, document)

      send(handler, {:continue, nil})

      refute_receive {_function, _request, _handler}, 400
    end

    test "sends it the latest text of the documents that change while it initializes", %{
      project: project
    } do
      document = open(project, "lib/edit.ex", "")
      block_handler("initialize")
      build(project, [mix_project(project)])
      assert_receive {:initialize, _request, handler}
      Extensions.notify(project, :did_change, edit(document, 1, "TODO"))
      send(handler, {:continue, nil})

      assert_receive {:lint, %{facet: :did_open, version: 1, source: "TODO"}, _handler}
    end

    test "stops initializing it when the next build turns it off", %{project: project} do
      block_handler("initialize")
      build(project, [mix_project(project)])
      assert_receive {:initialize, _request, handler}
      ref = Process.monitor(handler)
      build(project, [mix_project(project, dependencies: [])])

      assert_receive {:DOWN, ^ref, :process, _pid, :killed}
      assert_receive {:shutdown, _request, _handler}
    end

    test "calls the other handlers of an extension without initialize", %{project: project} do
      put_facets(%{"did_open" => [registration("lint")]})
      open(project, "lib/open.ex", "")
      build(project, [mix_project(project)])

      assert_receive {:lint, %{facet: :did_open}}
      refute_received {:initialize, _request}
    end

    test "initializes it again after an error result in the next build", %{project: project} do
      open(project, "lib/open.ex", "TODO")
      block_handler("initialize")
      build(project, [mix_project(project)])
      assert_receive {:initialize, _request, handler}
      ref = Process.monitor(handler)
      send(handler, {:continue, {:error, "no config"}})
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}

      build(project, [mix_project(project)])
      assert_receive {:initialize, _request, _handler}
      refute_received {:lint, _request, _handler}
    end
  end

  describe "building the project again" do
    setup %{project: project} do
      %{uri: uri} = open(project, "lib/open.ex", "TODO")
      build(project, [mix_project(project)])
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
      assert_receive {:initialize, _request}
      assert_receive {:lint, _request}
      {:ok, uri: uri}
    end

    test "restarts the extensions whose projects change", %{project: project} do
      build(project, [mix_project(project), mix_project(project, app: "web")])

      assert_receive {first, %{projects: [%{app: "project"}]}}
      assert_receive {second, %{projects: [%{app: "project"}, %{app: "web"}]}}
      assert {first, second} == {:shutdown, :initialize}
    end

    test "stops the running handlers before it shuts an extension down", %{
      project: project,
      uri: uri
    } do
      block_handler("lint")
      open(project, "lib/slow.ex", "")
      assert_receive {:lint, %{facet: :did_open}, handler}
      ref = Process.monitor(handler)
      build(project, [mix_project(project, dependencies: [])])

      assert_receive {:DOWN, ^ref, :process, _pid, :killed}
      assert_receive {:shutdown, _request, _handler}

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "clears the diagnostics of the extensions that it turns off", %{
      project: project,
      uri: uri
    } do
      build(project, [mix_project(project, settings: %{"lint" => false})])

      assert_receive {:shutdown, _request}

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}

      refute_received {:initialize, _request}
    end

    test "clears the diagnostics of the extensions that it no longer depends on", %{
      project: project,
      uri: uri
    } do
      patch(Indexer, :facets_by_app, fn _project -> %{} end)
      build(project, [mix_project(project, dependencies: [])])

      assert_receive {:shutdown, _request}

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "keeps the extensions whose projects are the same", %{project: project} do
      build(project, [mix_project(project)])
      Extensions.notify(project, :did_save, open(project, "lib/save.ex", ""))

      assert_receive {:lint, %{facet: :did_save}}
      refute_received {:shutdown, _request}
    end
  end

  describe "document events" do
    setup %{project: project} do
      open(project, "lib/first.ex", "")

      build(project, [
        mix_project(project, app: nil),
        mix_project(project,
          app: "web",
          path: Path.join(Project.root_path(project), "apps/web"),
          settings: %{"lint" => [did_save: false]}
        )
      ])

      assert_receive {:initialize, _request}
      assert_receive {:lint, %{facet: :did_open}}
      :ok
    end

    test "sends the latest text once changes stop", %{project: project} do
      document = open(project, "lib/edit.ex", "")
      assert_receive {:lint, %{facet: :did_open}}

      for version <- 1..3 do
        Extensions.notify(project, :did_change, edit(document, version, "version #{version}"))
      end

      assert_receive {:lint, %{facet: :did_change, version: 3, source: "version 3"}}
      refute_received {:lint, _request}
    end

    test "waits for the longest delay of the handlers", %{project: project} do
      put_facets(%{
        "did_open" => [registration("open")],
        "did_change" => [
          Map.put(registration("lint"), "delay", 10),
          Map.put(registration("check"), "delay", 600)
        ]
      })

      build(project, [mix_project(project)])
      assert_receive {:open, _request}
      %{uri: uri} = document = open(project, "lib/edit.ex", "")
      assert_receive {:open, %{uri: ^uri}}
      Extensions.notify(project, :did_change, document)

      refute_receive {:lint, _request}, 450
      assert_receive {:lint, %{facet: :did_change}}
    end

    test "waits for the delay in the settings of the project", %{project: project} do
      build(project, [mix_project(project, settings: %{"lint" => [did_change: [delay: 600]]})])
      assert_receive {:lint, %{facet: :did_open}}
      Extensions.notify(project, :did_change, open(project, "lib/edit.ex", ""))

      refute_receive {:lint, %{facet: :did_change}}, 450
      assert_receive {:lint, %{facet: :did_change}}
    end

    test "calls the handlers of a document while others run", %{project: project} do
      block_handler("lint")
      %{uri: slow_uri} = open(project, "lib/slow.ex", "")
      %{uri: uri} = open(project, "lib/edit.ex", "")

      assert_receive {:lint, %{uri: ^slow_uri}, _handler}
      assert_receive {:lint, %{uri: ^uri}, _handler}
    end

    test "calls the handlers of a document after one of them crashes", %{project: project} do
      block_handler("lint")
      document = open(project, "lib/edit.ex", "")
      assert_receive {:lint, %{facet: :did_open}, handler}
      Process.exit(handler, :kill)
      Extensions.notify(project, :did_save, document)

      assert_receive {:lint, %{facet: :did_save}, _handler}
    end

    test "calls the next handler after one of them raises", %{project: project} do
      put_facets(%{"did_open" => [registration("check"), registration("lint")]})

      patch_handlers(fn
        :check, _request -> raise "check failed"
        :lint, request -> lint(:lint, request)
      end)

      build(project, [mix_project(project)])
      %{uri: uri} = open(project, "lib/raise.ex", "TODO")

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: [_]}}}
    end

    test "skips the diagnostics of a handler when the document changes", %{project: project} do
      %{uri: uri} = document = open(project, "lib/edit.ex", "TODO")
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
      block_handler("lint")
      Extensions.notify(project, :did_save, document)
      assert_receive {:lint, %{facet: :did_save}, handler}

      Extensions.notify(project, :did_change, edit(document, 1, "\nTODO"))
      assert_receive {:lint, %{facet: :did_change, version: 1}, _handler}
      send(handler, {:continue, %{diagnostics: []}})

      refute_receive {:transport, %TextDocumentPublishDiagnostics{params: %{uri: ^uri}}}
    end

    test "skips the diagnostics of a handler when the document opens again with other text", %{
      project: project
    } do
      block_handler("lint")
      document = open(project, "lib/edit.ex", "TODO")
      assert_receive {:lint, %{source: "TODO"} = request, handler}
      Extensions.notify(project, :did_close, document)
      :ok = Document.Store.close(document.uri)
      open(project, "lib/edit.ex", "")
      assert_receive {:lint, %{source: ""}, _handler}

      send(handler, {:continue, lint(:lint, request)})

      refute_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
    end

    test "clears the diagnostics of a changed document while a handler runs", %{project: project} do
      put_facets(%{"did_open" => [registration("open")], "did_save" => [registration("lint")]})
      build(project, [mix_project(project)])
      %{uri: uri} = document = open(project, "lib/edit.ex", "TODO")
      assert_receive {:open, %{uri: ^uri}}
      Extensions.notify(project, :did_save, document)
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
      block_handler("lint")
      Extensions.notify(project, :did_save, open(project, "lib/slow.ex", ""))
      assert_receive {:lint, _request, _handler}

      Extensions.notify(project, :did_change, edit(document, 1, "\nTODO"))

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "replaces the diagnostics of a handler", %{project: project} do
      %{uri: uri} = document = open(project, "lib/edit.ex", "TODO")
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}

      Extensions.notify(project, :did_save, edit(document, 1, "done"))

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "clears the diagnostics of a changed document", %{project: project} do
      put_facets(%{"did_open" => [registration("open")], "did_save" => [registration("lint")]})
      build(project, [mix_project(project)])
      %{uri: uri} = document = open(project, "lib/edit.ex", "TODO")
      assert_receive {:open, %{uri: ^uri}}
      Extensions.notify(project, :did_save, document)
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}

      Extensions.notify(project, :did_change, edit(document, 1, "\nTODO"))

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "keeps the diagnostics of a changed document until its handler runs", %{
      project: project
    } do
      %{uri: uri} = document = open(project, "lib/edit.ex", "TODO")
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}

      Extensions.notify(project, :did_change, edit(document, 1, "done"))

      refute_receive {:transport, %TextDocumentPublishDiagnostics{params: %{uri: ^uri}}}, 200

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "clears the diagnostics of a closed document", %{project: project} do
      %{uri: uri} = document = open(project, "lib/close.ex", "TODO")
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}

      Extensions.notify(project, :did_close, document)
      assert_receive {:close, %{facet: :did_close, uri: ^uri}}

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{params: %{uri: ^uri, diagnostics: []}}}
    end

    test "sends the umbrella child that contains the document", %{project: project} do
      open(project, "apps/web/lib/web.ex", "")

      assert_receive {:lint, %{app: "web", app_path: path}}
      assert path == Path.join(Project.root_path(project), "apps/web")
    end

    test "uses the settings of the umbrella child that contains the document", %{
      project: project
    } do
      document = open(project, "apps/web/lib/web.ex", "")
      Extensions.notify(project, :did_save, document)
      Extensions.notify(project, :did_save, open(project, "lib/root.ex", ""))

      assert_receive {:lint, %{facet: :did_open, app: "web"}}
      assert_receive {:lint, %{facet: :did_save, app: app}}
      assert app == nil
    end

    test "skips the documents of other languages", %{project: project} do
      Extensions.notify(project, :did_save, open(project, "lib/page.heex", "", "phoenix-heex"))
      Extensions.notify(project, :did_save, open(project, "lib/page.ex", ""))

      assert_receive {:lint, request}
      assert request.language_id == "elixir"
    end

    test "keeps the diagnostics of a handler that returns invalid ones", %{project: project} do
      document = open(project, "lib/invalid.ex", "TODO")
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}

      patch_handlers(fn _function, _request -> %{diagnostics: [%{message: :invalid}]} end)

      Extensions.notify(project, :did_save, document)
      Extensions.notify(project, :did_close, document)

      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: []}}}
      refute_received {:transport, %TextDocumentPublishDiagnostics{}}
    end
  end

  describe "post-compile handlers" do
    setup %{project: project} do
      on_exit(fn -> File.rm_rf!(Project.workspace_path(project, "extensions")) end)
    end

    test "run after a successful build", %{project: project} do
      root_path = Project.root_path(project)
      storage_path = Project.workspace_path(project, ["extensions", "lint"])
      put_compile_handler()
      compile(project, [mix_project(project, dependencies: ["project", "lint"])])

      assert_receive {:compile, request}

      assert request == %{
               facet: :did_compile,
               root_path: root_path,
               storage_path: storage_path,
               build_path: "build",
               config: [app: :project],
               apps: [
                 %{app: "project", path: root_path, ebin: Path.join("build", "lib/project/ebin")}
               ],
               dependencies: [%{app: "lint", ebin: Path.join("build", "lib/lint/ebin")}]
             }

      assert File.dir?(storage_path)
      uri = file_uri(project, "lib/project.ex")

      assert_receive {:transport,
                      %TextDocumentPublishDiagnostics{
                        params: %{uri: ^uri, diagnostics: [%{message: "found a warning"}]}
                      }}
    end

    test "wait for a build that succeeds", %{project: project} do
      put_compile_handler()
      compile(project, [mix_project(project)], :error)
      assert_receive {:initialize, _request}
      refute_receive {:compile, _request}

      compile(project, [mix_project(project)])
      assert_receive {:compile, _request}
    end

    test "run once after builds stop for the delay of the extension", %{project: project} do
      put_compile_handler(%{"delay" => 300})
      for _build <- 1..3, do: compile(project, [mix_project(project)])

      refute_receive {:compile, _request}, 200
      assert_receive {:compile, _request}
      refute_receive {:compile, _request}, 400
    end

    test "wait for the longest delay of the umbrella children", %{project: project} do
      put_compile_handler()

      compile(project, [
        mix_project(project, app: "fast", settings: %{"lint" => [did_compile: [delay: 10]]}),
        mix_project(project, app: "slow", settings: %{"lint" => [did_compile: [delay: 300]]})
      ])

      refute_receive {:compile, _request}, 200
      assert_receive {:compile, _request}
    end

    test "wait again when a build starts during the delay", %{project: project} do
      put_compile_handler(%{"delay" => 100})
      compile(project, [mix_project(project)])
      assert_receive {:initialize, _request}
      EngineApi.broadcast(project, project_compile_requested())

      refute_receive {:compile, _request}, 300
    end

    test "skip the diagnostics of an earlier build that finishes last", %{project: project} do
      put_compile_handler()
      block_handler("compile")
      compile(project, [mix_project(project)])
      assert_receive {:compile, _request, first}
      compile(project, [mix_project(project)])
      assert_receive {:compile, request, second}

      send(second, {:continue, lint(:compile, request)})
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
      send(first, {:continue, %{diagnostics: []}})

      refute_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: []}}}
    end

    test "stop before the extension restarts", %{project: project} do
      put_compile_handler()
      block_handler("compile")
      compile(project, [mix_project(project)])
      assert_receive {:initialize, _request, _handler}
      assert_receive {:compile, _request, handler}
      ref = Process.monitor(handler)
      compile(project, [mix_project(project), mix_project(project, app: "web")])

      assert_receive {:DOWN, ^ref, :process, _pid, :killed}
      assert_receive {:shutdown, _request, _handler}
      assert_receive {:initialize, _request, _handler}
    end

    test "run while documents change", %{project: project} do
      put_compile_handler(%{}, %{"did_change" => [registration("lint")]})
      block_handler("compile")
      compile(project, [mix_project(project)])
      assert_receive {:compile, _request, _handler}
      Extensions.notify(project, :did_change, open(project, "lib/edit.ex", ""))

      assert_receive {:lint, %{facet: :did_change}, _handler}, 1000
    end

    test "run while a document handler runs", %{project: project} do
      put_compile_handler(%{}, %{"did_open" => [registration("lint")]})
      block_handler("lint")
      compile(project, [mix_project(project)])
      assert_receive {:compile, _request, _handler}
      open(project, "lib/slow.ex", "")
      assert_receive {:lint, _request, _handler}

      compile(project, [mix_project(project)])
      assert_receive {:compile, _request, _handler}
    end

    test "skip the files that change while they run", %{project: project} do
      path = Path.join(Project.root_path(project), "lib/project.ex")
      on_exit(fn -> File.touch!(path) end)
      put_compile_handler()
      block_handler("compile")
      compile(project, [mix_project(project)])
      assert_receive {:compile, request, handler}
      File.touch!(path, System.os_time(:second) + 10)

      send(handler, {:continue, lint(:compile, request)})

      refute_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
    end

    test "skip the documents with unsaved changes", %{project: project} do
      put_compile_handler()
      project |> open("lib/project.ex", "") |> edit(1, "\n")
      compile(project, [mix_project(project)])

      assert_receive {:compile, _request}
      refute_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
    end

    test "clear their diagnostics in a changed document", %{project: project} do
      put_compile_handler()
      compile(project, [mix_project(project)])
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}

      document = project |> open("lib/project.ex", "") |> edit(1, "\n")
      Extensions.notify(project, :did_change, document)

      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: params}}
      assert {params.uri, params.diagnostics} == {document.uri, []}
    end

    test "clear their diagnostics when the project disables them", %{project: project} do
      put_compile_handler()
      compile(project, [mix_project(project)])
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: [_]}}}
      assert_receive {:compile, _request}

      compile(project, [mix_project(project, settings: %{"lint" => [did_compile: false]})])
      assert_receive {:transport, %TextDocumentPublishDiagnostics{params: %{diagnostics: []}}}
      refute_receive {:compile, _request}
    end
  end

  defp put_compile_handler(fields \\ %{}, facets \\ %{}) do
    put_facets(
      Map.merge(facets, %{
        "initialize" => [{"Elixir.Lint", "initialize", 1}],
        "shutdown" => [{"Elixir.Lint", "shutdown", 1}],
        "did_compile" => [Map.put(fields, "handler", {"Elixir.Lint", "compile", 1})]
      })
    )
  end

  defp compile(project, mix_projects, status \\ :success) do
    EngineApi.broadcast(project, project_compile_requested())

    EngineApi.broadcast(
      project,
      extension_projects(build_path: "build", config: [app: :project], mix_projects: mix_projects)
    )

    EngineApi.broadcast(project, project_compiled(status: status))
    EngineApi.broadcast(project, project_index_ready())
  end

  defp block_handler(blocked) do
    test_pid = self()

    patch_handlers(fn function, request ->
      send(test_pid, {function, request, self()})

      if function == String.to_existing_atom(blocked),
        do: receive(do: ({:continue, result} -> result))
    end)
  end

  defp patch_handlers(handle) do
    patch(EngineApi, :call_handler, fn _project, {"Elixir.Lint", function}, request ->
      handle.(String.to_existing_atom(function), request)
    end)
  end

  defp registration(function) do
    %{
      "handler" => {"Elixir.Lint", function, 1},
      "documents" => [%{"language_id" => "elixir"}]
    }
  end

  defp put_facets(facets) do
    patch(Indexer, :facets_by_app, fn _project -> %{"lint" => facets} end)
  end

  defp build(project, mix_projects) do
    EngineApi.broadcast(
      project,
      extension_projects(build_path: "build", mix_projects: mix_projects)
    )

    EngineApi.broadcast(project, project_index_ready())
  end

  defp mix_project(project, fields \\ []) do
    Enum.into(fields, %{
      app: "project",
      path: Project.root_path(project),
      dependencies: ["lint"],
      settings: %{}
    })
  end

  defp open(project, path, text, language_id \\ "elixir") do
    uri = file_uri(project, path)
    :ok = Document.Store.open(uri, text, 0, language_id)
    {:ok, document} = Document.Store.fetch(uri)
    Extensions.notify(project, :did_open, document)
    document
  end

  defp edit(document, version, text) do
    {:ok, document} =
      Document.Store.get_and_update(
        document.uri,
        &Document.apply_content_changes(&1, version, [%{text: text}])
      )

    document
  end

  defp lint(:lint, %{source: "TODO"}) do
    range = %{start: %{line: 1, character: 1}, end: %{line: 1, character: 5}}
    %{diagnostics: [%{range: range, message: "found TODO"}]}
  end

  defp lint(:lint, _request), do: %{diagnostics: []}

  defp lint(:compile, %{root_path: root_path}) do
    range = %{start: %{line: 1, character: 1}, end: %{line: 1, character: 5}}
    path = Path.join(root_path, "lib/project.ex")
    %{diagnostics: [%{path: path, range: range, message: "found a warning"}]}
  end

  defp lint(_function, _request), do: nil
end
