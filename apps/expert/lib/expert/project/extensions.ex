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
    defstruct [:project, :build, compiled?: false, mix_projects: [], extensions: %{}]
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
    EngineApi.register_listener(project, self(), [
      project_compile_requested(),
      extension_projects(),
      project_compiled(),
      project_index_ready()
    ])

    {:ok, %State{project: project}}
  end

  @impl GenServer
  def handle_cast({_facet, %Document{}} = event, %State{} = state) do
    for {_app, pid} <- state.extensions, do: Extension.notify(pid, event)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(project_compile_requested(), %State{} = state) do
    for {_app, pid} <- state.extensions, do: Extension.notify(pid, :compile_requested)
    {:noreply, %State{state | compiled?: false}}
  end

  def handle_info(
        extension_projects(build_path: build_path, config: config, mix_projects: mix_projects),
        %State{} = state
      ) do
    build = build(build_path, config, mix_projects)
    {:noreply, %State{state | mix_projects: mix_projects, build: build}}
  end

  def handle_info(project_compiled(status: status), %State{} = state) do
    {:noreply, %State{state | compiled?: status == :success}}
  end

  def handle_info(project_index_ready(), %State{} = state) do
    configs = configs(state)
    extensions = start_extensions(state, configs)

    build = if state.compiled?, do: state.build
    for {app, pid} <- extensions, do: Extension.notify(pid, {:configure, configs[app], build})

    {:noreply, %State{state | extensions: extensions}}
  end

  defp build(build_path, config, mix_projects) do
    apps =
      for %{app: app, path: path} when is_binary(app) <- mix_projects,
          do: %{app: app, path: path, ebin: ebin(build_path, app)}

    dependencies =
      for app <- mix_projects |> Enum.flat_map(& &1.dependencies) |> Enum.uniq(),
          not Enum.any?(apps, &(&1.app == app)),
          do: %{app: app, ebin: ebin(build_path, app)}

    %{build_path: build_path, config: config, apps: apps, dependencies: dependencies}
  end

  defp ebin(build_path, app), do: Path.join([build_path, "lib", app, "ebin"])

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
