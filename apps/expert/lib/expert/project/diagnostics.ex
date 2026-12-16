defmodule Expert.Project.Diagnostics do
  use GenServer

  import Forge.EngineApi.Messages

  alias Expert.EngineApi
  alias Expert.Project.Diagnostics.State
  alias Forge.Formats
  alias Forge.Project
  alias GenLSP.Notifications.TextDocumentPublishDiagnostics
  alias GenLSP.Structures

  require Logger

  def start_link(%Project{} = project) do
    GenServer.start_link(__MODULE__, [project], name: name(project))
  end

  def child_spec(%Project{} = project) do
    %{
      id: {__MODULE__, Project.unique_name(project)},
      start: {__MODULE__, :start_link, [project]}
    }
  end

  def replace_extension_diagnostics(%Project{} = project, source, diagnostics_by_uri) do
    GenServer.cast(name(project), {:replace_extension_diagnostics, source, diagnostics_by_uri})
  end

  def clear_extension_diagnostics(%Project{} = project, app, uri, kept_handlers) do
    GenServer.cast(name(project), {:clear_extension_diagnostics, app, uri, kept_handlers})
  end

  # GenServer callbacks

  @impl GenServer
  def init([%Project{} = project]) do
    EngineApi.register_listener(project, self(), [
      file_diagnostics(),
      project_compile_requested(),
      project_compiled(),
      project_diagnostics()
    ])

    state = State.new(project)
    {:ok, state}
  end

  @impl GenServer
  def handle_cast({:replace_extension_diagnostics, source, diagnostics_by_uri}, %State{} = state) do
    {uris, state} = State.replace_extension_diagnostics(state, source, diagnostics_by_uri)
    for uri <- uris, do: publish(uri, State.get(state, uri))
    {:noreply, state}
  end

  def handle_cast({:clear_extension_diagnostics, app, uri, kept_handlers}, %State{} = state) do
    case State.clear_extension_diagnostics(state, app, uri, kept_handlers) do
      ^state ->
        {:noreply, state}

      state ->
        publish(uri, State.get(state, uri))
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info(project_compile_requested(), %State{} = state) do
    state = State.clear_all_flushed(state)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(
        project_diagnostics(build_number: build_number, diagnostics: diagnostics),
        %State{} = state
      ) do
    state =
      Enum.reduce(diagnostics, state, fn diagnostic, state ->
        State.add(state, build_number, diagnostic)
      end)

    publish_diagnostics(state)

    {:noreply, state}
  end

  @impl GenServer
  def handle_info(
        file_diagnostics(uri: uri, build_number: build_number, diagnostics: diagnostics),
        %State{} = state
      ) do
    state = State.clear_stale_project_diagnostics(state, uri)

    state =
      case diagnostics do
        [] ->
          State.clear(state, uri)

        diagnostics ->
          Enum.reduce(diagnostics, state, fn diagnostic, state ->
            State.add_file(state, build_number, diagnostic)
          end)
      end

    publish_diagnostics(state)

    {:noreply, state}
  end

  @impl GenServer
  def handle_info(
        project_compiled(elapsed_ms: elapsed_ms),
        %State{} = state
      ) do
    project_name = Project.name(state.project)
    Logger.info("Compiled #{project_name} in #{Formats.time(elapsed_ms, unit: :millisecond)}")

    {:noreply, state}
  end

  # Private

  defp publish_diagnostics(%State{} = state) do
    Enum.each(State.diagnostics_by_uri(state), fn {uri, diagnostics} ->
      publish(uri, diagnostics)
    end)
  end

  defp publish(uri, diagnostics) do
    with {:ok, diagnostics} <- Expert.Protocol.Convert.to_lsp(diagnostics) do
      GenLSP.notify(Expert.get_lsp(), %TextDocumentPublishDiagnostics{
        params: %Structures.PublishDiagnosticsParams{uri: uri, diagnostics: diagnostics}
      })
    end
  end

  defp name(%Project{} = project) do
    :"#{Project.unique_name(project)}::diagnostics"
  end
end
