defmodule Expert.Project.ScriptTest do
  use ExUnit.Case, async: false
  use Patch

  import Expert.Test.Protocol.TransportSupport
  import Forge.Test.EventualAssertions

  alias Expert.EngineApi
  alias Expert.Project.Store
  alias Expert.State
  alias Expert.Workspace
  alias Forge.Document
  alias GenLSP.Notifications
  alias GenLSP.Structures

  @moduletag :tmp_dir
  @moduletag timeout: :timer.minutes(3)

  @engine_timeout :timer.seconds(60)

  setup :with_patched_transport

  setup %{tmp_dir: tmp_dir} do
    start_supervised!({DynamicSupervisor, Expert.EngineBuild.DynamicSupervisor.options()})
    start_supervised!(Expert.EngineBuilds)
    start_supervised!({Forge.NodePortMapper, []})
    start_supervised!(Expert.Application.document_store_child_spec())
    start_supervised!({Store, []})
    start_supervised!({DynamicSupervisor, Expert.Project.DynamicSupervisor.options()})
    start_supervised!({Task.Supervisor, name: :expert_task_queue})

    Expert.Configuration.new() |> Expert.Configuration.set()
    [tmp_dir] |> Workspace.new() |> Workspace.set_workspace()

    on_exit(fn ->
      Workspace.set_workspace(nil)
      :persistent_term.erase(Expert.Configuration)
    end)

    dependency = Path.join(tmp_dir, "script_dependency")
    File.mkdir_p!(Path.join(dependency, "lib"))

    File.write!(Path.join(dependency, "mix.exs"), """
    defmodule ScriptDependency.MixProject do
      use Mix.Project

      def project do
        [app: :script_dependency, version: "0.1.0"]
      end
    end
    """)

    File.write!(Path.join([dependency, "lib", "script_dependency.ex"]), ~S"""
    defmodule ScriptDependency do
      @greeting Application.compile_env(:script_dependency, :greeting, "none")

      @doc "Greets with #{@greeting}."
      def hello, do: @greeting
    end
    """)

    script = Path.join(tmp_dir, "fetch.exs")

    text = """
    Mix.install([{:script_dependency, path: "script_dependency"}],
      config: [script_dependency: [greeting: "hi"]]
    )

    ScriptDependency.hello()
    """

    File.write!(script, text)

    [uri: Document.Path.to_uri(script), text: text]
  end

  defp open(uri, text) do
    State.apply(%State{initialized?: true}, %Notifications.TextDocumentDidOpen{
      params: %Structures.DidOpenTextDocumentParams{
        text_document: %Structures.TextDocumentItem{
          uri: uri,
          text: text,
          version: 1,
          language_id: "elixir"
        }
      }
    })
  end

  defp close(uri) do
    State.apply(%State{initialized?: true}, %Notifications.TextDocumentDidClose{
      params: %Structures.DidCloseTextDocumentParams{
        text_document: %Structures.TextDocumentIdentifier{uri: uri}
      }
    })
  end

  defp save(uri, text) do
    File.write!(Document.Path.from_uri(uri), text)

    :ok = Document.Store.close(uri)
    :ok = Document.Store.open(uri, text, 2, "elixir")

    State.apply(%State{initialized?: true}, %Notifications.TextDocumentDidSave{
      params: %Structures.DidSaveTextDocumentParams{
        text_document: %Structures.TextDocumentIdentifier{uri: uri}
      }
    })
  end

  test "opening a script installs its dependencies in an engine of its own", %{
    uri: uri,
    text: text
  } do
    assert {:ok, _state} = open(uri, text)
    assert %Forge.Project{kind: :script} = project = Store.find_by_root_uri(uri)

    assert_eventually Store.ready?(project), @engine_timeout

    assert_eventually {:ok, %{functions_and_macros: %{hello: [%{doc: "Greets with hi."}]}}} =
                        EngineApi.docs(project, ScriptDependency),
                      @engine_timeout
  end

  test "opening a script indexes its dependencies", %{uri: uri, text: text} do
    assert {:ok, _state} = open(uri, text)
    project = Store.find_by_root_uri(uri)

    assert_eventually Store.ready?(project), @engine_timeout

    assert_eventually {:ok, [_ | _]} =
                        Expert.Search.Store.exact(project, "ScriptDependency",
                          subtype: :definition
                        ),
                      @engine_timeout
  end

  test "saving the script with other arguments installs them in a new engine", %{
    uri: uri,
    text: text
  } do
    assert {:ok, _state} = open(uri, text)
    project = Store.find_by_root_uri(uri)
    assert_eventually Store.ready?(project), @engine_timeout

    assert {:ok, _state} = save(uri, String.replace(text, ~s|"hi"|, ~s|"hello"|))

    assert %Forge.Project{} = replaced = Store.find_by_root_uri(uri)
    assert replaced.mix_install != project.mix_install
    assert_eventually Store.ready?(replaced), @engine_timeout

    assert_eventually {:ok, %{functions_and_macros: %{hello: [%{doc: "Greets with hello."}]}}} =
                        EngineApi.docs(replaced, ScriptDependency),
                      @engine_timeout
  end

  test "saving the script without the call drops its project", %{uri: uri, text: text} do
    assert {:ok, _state} = open(uri, text)
    project = Store.find_by_root_uri(uri)
    assert_eventually Store.ready?(project), @engine_timeout

    assert {:ok, _state} = save(uri, "IO.puts(1)\n")

    assert Store.find_by_root_uri(uri) == nil

    assert_eventually Process.whereis(Expert.Project.Supervisor.name(project)) == nil,
                      @engine_timeout
  end

  test "closing the script stops its engine", %{uri: uri, text: text} do
    assert {:ok, _state} = open(uri, text)
    project = Store.find_by_root_uri(uri)
    assert_eventually Store.ready?(project), @engine_timeout

    assert {:ok, _state} = close(uri)

    assert Store.find_by_root_uri(uri) == nil

    assert_eventually Process.whereis(Expert.Project.Supervisor.name(project)) == nil,
                      @engine_timeout
  end
end
