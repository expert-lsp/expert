defmodule Expert.Project.Extensions do
  @moduledoc """
  Starts the extensions of a project and sends them its document events.
  """

  use GenServer

  import Forge.EngineApi.Messages

  alias Expert.EngineApi
  alias Expert.Integrations.Extensions.Indexer
  alias Expert.Project.Extension
  alias Forge.Document
  alias Forge.Project

  defmodule State do
    defstruct [:project, mix_projects: [], extensions: %{}]
  end

  def start_link(%Project{} = project) do
    GenServer.start_link(__MODULE__, project, name: name(project))
  end

  def notify(%Project{} = project, facet, %Document{} = document) do
    GenServer.cast(name(project), {facet, document})
  end

  defp name(%Project{} = project) do
    :"#{Project.unique_name(project)}::extensions"
  end

  @impl GenServer
  def init(%Project{} = project) do
    EngineApi.register_listener(project, self(), [extension_projects(), project_index_ready()])
    {:ok, %State{project: project}}
  end

  @impl GenServer
  def handle_cast({_facet, %Document{}} = event, %State{} = state) do
    for {_app, pid} <- state.extensions, do: Extension.notify(pid, event)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(extension_projects(mix_projects: mix_projects), %State{} = state) do
    {:noreply, %State{state | mix_projects: mix_projects}}
  end

  def handle_info(project_index_ready(), %State{} = state) do
    configs = configs(state)
    extensions = start_extensions(state, configs)
    for {app, pid} <- extensions, do: Extension.notify(pid, {:configure, configs[app]})

    {:noreply, %State{state | extensions: extensions}}
  end

  defp configs(%State{} = state) do
    for {app, facets} <- Indexer.facets_by_app(state.project),
        mix_projects = mix_projects(state, app),
        Enum.any?(mix_projects, & &1.setting),
        into: %{},
        do: {app, %{facets: facets, mix_projects: mix_projects}}
  end

  defp start_extensions(%State{} = state, configs) do
    for {app, _config} <- configs,
        not is_map_key(state.extensions, app),
        into: state.extensions do
      {:ok, pid} = Extension.start_link(state.project, app)
      {app, pid}
    end
  end

  defp mix_projects(%State{} = state, extension) do
    for %{app: app, path: path} = mix_project <- state.mix_projects do
      setting =
        extension in mix_project.dependencies and Map.get(mix_project.settings, extension, true)

      %{app: app, path: path, setting: setting}
    end
  end
end
