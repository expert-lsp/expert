defmodule Expert.Project.ExtensionTest do
  use ExUnit.Case, async: false
  use Patch

  import Expert.Test.Protocol.TransportSupport
  import Forge.Test.Fixtures

  alias Expert.EngineApi
  alias Expert.Project.Extensions
  alias Forge.Document
  alias Forge.EngineApi.Messages
  alias Forge.Project
  alias GenLSP.Notifications.TextDocumentPublishDiagnostics

  require Messages

  @project_compile_timeout :timer.seconds(15)
  @project_index_timeout :timer.seconds(30)

  setup do
    project = project(:extension)
    on_exit(fn -> File.rm_rf!(Project.workspace_path(project)) end)
    with_patched_transport()

    start_supervised!({Task.Supervisor, name: :expert_task_queue})
    start_supervised!({DynamicSupervisor, Expert.EngineBuild.DynamicSupervisor.options()})
    start_supervised!(Expert.EngineBuilds)
    start_supervised!({Forge.NodePortMapper, []})
    start_supervised!(Expert.Application.document_store_child_spec())
    start_supervised!({Expert.Project.Store, []})
    Expert.Project.Store.add_projects([project])
    start_supervised!({DynamicSupervisor, Expert.Project.DynamicSupervisor.options()})
    start_supervised!({Expert.Project.Supervisor, project})

    :ok =
      EngineApi.register_listener(project, self(), [
        Messages.project_compiled(),
        Messages.project_index_ready()
      ])

    assert_receive Messages.project_compiled(), @project_compile_timeout
    assert_receive Messages.project_index_ready(project: ^project), @project_index_timeout

    {:ok, project: project}
  end

  test "publishes the diagnostics of the handlers in the project", %{project: project} do
    uri = file_uri(project, "lib/opened.ex")
    :ok = Document.Store.open(uri, "defmodule Opened do\nend\n", 1, "elixir")
    {:ok, document} = Document.Store.fetch(uri)
    Extensions.notify(project, :did_open, document)

    assert_receive {:transport,
                    %TextDocumentPublishDiagnostics{
                      params: %{uri: ^uri, diagnostics: [diagnostic]}
                    }},
                   5000

    assert diagnostic.message == "opened in extension"
    assert diagnostic.source == "extension"
  end

  test "publishes the diagnostics of the post-compile handlers", %{project: project} do
    uri = file_uri(project, "lib/extension.ex")

    assert_receive {:transport,
                    %TextDocumentPublishDiagnostics{
                      params: %{uri: ^uri, diagnostics: [diagnostic]}
                    }},
                   5000

    assert diagnostic.message == "compiled extension"
  end
end
