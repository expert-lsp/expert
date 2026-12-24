defmodule Expert.Project.Extension do
  @moduledoc """
  Calls the handlers of an extension when their events happen.

  Events are ignored until `:initialize` finishes, and the calls that still run
  stop before `:shutdown`.
  """

  use GenServer

  alias Expert.Document.Lookup
  alias Expert.EngineApi
  alias Expert.Integrations.Extensions.Handlers
  alias Expert.Project.Diagnostics
  alias Expert.Project.Store
  alias Expert.Search.Subject
  alias Forge.Document
  alias Forge.Project

  require Logger

  @change_delay_millis 300

  defmodule State do
    defstruct [
      :project,
      :app,
      :config,
      :build,
      :compile_timer,
      ready?: false,
      reported: 0,
      calls: %{},
      change_timers: %{}
    ]
  end

  def start_link(%Project{} = project, app) do
    GenServer.start_link(__MODULE__, [project, app])
  end

  def notify(pid, event), do: GenServer.cast(pid, event)

  @impl GenServer
  def init([%Project{} = project, app]) do
    {:ok, %State{project: project, app: app}}
  end

  @impl GenServer
  def handle_cast({:configure, config, build}, %State{config: config} = state) do
    state = %State{state | build: build}

    if state.ready? or state.calls != %{},
      do: {:noreply, start_compile_timer(state)},
      else: {:noreply, initialize(state)}
  end

  def handle_cast({:configure, config, build}, %State{project: project, app: app} = state) do
    shut_down(state)
    {:noreply, initialize(%State{project: project, app: app, config: config, build: build})}
  end

  def handle_cast(:compile_requested, %State{} = state) do
    {:noreply, %State{state | build: nil, compile_timer: nil}}
  end

  def handle_cast({_facet, %Document{}}, %State{ready?: false} = state), do: {:noreply, state}

  def handle_cast({:did_open, document}, %State{} = state), do: {:noreply, open(state, document)}

  # Documents can close before the extension opens them.
  def handle_cast({_facet, %Document{uri: uri}}, %State{change_timers: timers} = state)
      when not is_map_key(timers, uri),
      do: {:noreply, state}

  def handle_cast({:did_change, %Document{uri: uri} = document}, %State{} = state) do
    registrations = registrations(state.config, :did_change, document)
    mix_project = mix_project(state.config, document)
    delay = Handlers.delay(mix_project, :did_change, registrations, @change_delay_millis)
    timer = :erlang.start_timer(delay, self(), uri)

    # Changes can move the text of these diagnostics, so we clear them until a handler runs again.
    Diagnostics.clear_extension_diagnostics(
      state.project,
      state.app,
      uri,
      handlers(registrations)
    )

    {:noreply, %State{state | change_timers: Map.put(state.change_timers, uri, timer)}}
  end

  def handle_cast({:did_save, document}, %State{} = state) do
    {:noreply, call_document(state, :did_save, document)}
  end

  def handle_cast({:did_close, %Document{uri: uri} = document}, %State{} = state) do
    clear_diagnostics(state, uri)
    state = %State{state | change_timers: Map.delete(state.change_timers, uri)}
    {:noreply, call_document(state, :did_close, document)}
  end

  @impl GenServer
  def handle_info({:timeout, timer, :did_compile}, %State{compile_timer: timer} = state) do
    {:noreply, call_compile(state)}
  end

  def handle_info({:timeout, timer, uri}, %State{} = state) do
    with %{^uri => ^timer} <- state.change_timers,
         {:ok, document} <- Document.Store.fetch(uri) do
      {:noreply, call_document(state, :did_change, document)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_info({ref, result}, %State{calls: calls} = state) when is_map_key(calls, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  # The results of `:shutdown`, and of calls that finished right before we stopped them.
  def handle_info({ref, _result}, %State{} = state) when is_reference(ref), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %State{} = state) do
    {:noreply, finish(state, ref, {:error, :crashed})}
  end

  defp initialize(%State{config: nil} = state), do: state

  defp initialize(%State{} = state) do
    handlers = project_handlers(state.config, :initialize)
    call(state, :initialize, handlers, project_request(state))
  end

  defp shut_down(%State{config: nil}), do: :ok

  defp shut_down(%State{} = state) do
    for {uri, _timer} <- state.change_timers, do: clear_diagnostics(state, uri)
    for handler <- compile_handlers(state), do: replace_compile_diagnostics(state, handler, %{})

    for {ref, {pid, _call, _handlers, _request}} <- state.calls do
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end

    for handler <- project_handlers(state.config, :shutdown) do
      %Task{ref: ref} = start_handler(state, :shutdown, handler, project_request(state))

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      end
    end
  end

  defp call(%State{} = state, :initialize, [], _request), do: mark_ready(state)
  defp call(%State{} = state, _call, [], _request), do: state

  defp call(%State{} = state, call, [handler | _] = handlers, request) do
    %Task{ref: ref, pid: pid} = start_handler(state, call, handler, request)
    %State{state | calls: Map.put(state.calls, ref, {pid, call, handlers, request})}
  end

  defp start_handler(%State{project: project, app: app}, call, handler, request) do
    Task.Supervisor.async_nolink(:expert_task_queue, fn ->
      case EngineApi.call_handler(project, handler, request) do
        {:error, reason} -> {:error, reason}
        result -> {:ok, diagnostics(call, result, app)}
      end
    end)
  end

  defp finish(%State{} = state, ref, result) do
    {{_pid, call, [{module, function} = handler | handlers], request}, calls} =
      Map.pop!(state.calls, ref)

    state = %State{state | calls: calls}

    case result do
      {:ok, diagnostics} ->
        state |> report(call, handler, diagnostics) |> call(call, handlers, request)

      {:error, reason} ->
        Logger.warning(
          "Handler failed handler=#{Subject.module(module)}.#{function} reason=#{inspect(reason)}"
        )

        if call == :initialize, do: state, else: call(state, call, handlers, request)
    end
  end

  # The handlers of an earlier build can finish last, and only the latest results matter.
  defp report(
         %State{reported: reported} = state,
         {:did_compile, build, started},
         handler,
         diagnostics
       )
       when build >= reported do
    if diagnostics do
      diagnostics = Map.reject(diagnostics, fn {uri, _diagnostics} -> changed?(uri, started) end)
      replace_compile_diagnostics(state, handler, diagnostics)
    end

    %State{state | reported: build}
  end

  defp report(%State{} = state, {_facet, %Document{uri: uri} = document}, handler, diagnostics)
       when is_list(diagnostics) do
    if current?(state, document) do
      Diagnostics.replace_extension_diagnostics(
        state.project,
        {state.app, handler, uri},
        %{uri => diagnostics}
      )
    end

    state
  end

  defp report(%State{} = state, _call, _handler, _diagnostics), do: state

  # The document can change or close while a handler runs, and the result is for the old text.
  defp current?(%State{} = state, %Document{uri: uri, lines: lines}) do
    is_map_key(state.change_timers, uri) and
      match?({:ok, %Document{lines: ^lines}}, Document.Store.fetch(uri))
  end

  defp mark_ready(%State{} = state) do
    projects = Store.projects()

    Document.Store.open_documents()
    |> Enum.filter(&(Lookup.resolve(&1, projects).project.root_uri == state.project.root_uri))
    |> Enum.reduce(%State{state | ready?: true}, &open(&2, &1))
    |> start_compile_timer()
  end

  defp start_compile_timer(%State{ready?: ready?, build: build} = state)
       when not ready? or build == nil,
       do: state

  defp start_compile_timer(%State{config: config} = state) do
    mix_projects = Enum.filter(config.mix_projects, &Handlers.enabled?(&1, :did_compile))

    if compile_handlers(state) != [] and mix_projects != [] do
      timer = :erlang.start_timer(compile_delay(config, mix_projects), self(), :did_compile)
      %State{state | compile_timer: timer}
    else
      state
    end
  end

  # The projects of an umbrella build together, so we wait for the longest delay.
  defp compile_delay(config, mix_projects) do
    mix_projects
    |> Enum.map(&Handlers.delay(&1, :did_compile, config.facets["did_compile"], 0))
    |> Enum.max()
  end

  defp call_compile(%State{project: project, app: app} = state) do
    storage_path = Project.workspace_path(project, ["extensions", app])
    File.mkdir_p!(storage_path)

    request =
      Map.merge(state.build, %{
        facet: :did_compile,
        root_path: Project.root_path(project),
        storage_path: storage_path
      })

    build = System.unique_integer([:monotonic, :positive])
    call(state, {:did_compile, build, System.os_time()}, compile_handlers(state), request)
  end

  defp compile_handlers(%State{config: config}) do
    config.facets |> Map.get("did_compile", []) |> handlers()
  end

  defp replace_compile_diagnostics(%State{} = state, handler, diagnostics_by_uri) do
    Diagnostics.replace_extension_diagnostics(
      state.project,
      {state.app, handler},
      diagnostics_by_uri
    )
  end

  # The event of a document that we opened after initializing can come later.
  defp open(%State{change_timers: timers} = state, %Document{uri: uri})
       when is_map_key(timers, uri),
       do: state

  defp open(%State{} = state, %Document{} = document) do
    state = %State{state | change_timers: Map.put(state.change_timers, document.uri, nil)}
    call_document(state, :did_open, document)
  end

  defp call_document(%State{} = state, facet, %Document{} = document) do
    case registrations(state.config, facet, document) do
      [] ->
        state

      registrations ->
        mix_project = mix_project(state.config, document)

        request = %{
          facet: facet,
          uri: document.uri,
          path: document.path,
          language_id: document.language_id,
          version: document.version,
          source: Document.to_string(document),
          app: mix_project.app,
          app_path: mix_project.path,
          root_path: Project.root_path(state.project)
        }

        call(state, {facet, document}, handlers(registrations), request)
    end
  end

  defp project_request(%State{project: project, config: config}) do
    projects =
      for %{app: app, path: path, setting: setting} <- config.mix_projects,
          setting,
          do: %{app: app, path: path}

    %{root_path: Project.root_path(project), projects: projects}
  end

  defp project_handlers(config, facet) do
    for {module, function, 1} <- Map.get(config.facets, Atom.to_string(facet), []),
        do: {module, function}
  end

  defp mix_project(%{mix_projects: [root | children]}, %Document{path: path}) do
    Enum.find(children, root, &Forge.Path.contains?(path, &1.path))
  end

  defp registrations(config, facet, %Document{language_id: language_id} = document) do
    mix_project = mix_project(config, document)

    for %{"handler" => {_module, _function, 1}, "documents" => selectors} = registration <-
          Map.get(config.facets, Atom.to_string(facet), []),
        Handlers.enabled?(mix_project, facet),
        is_list(selectors) and %{"language_id" => language_id} in selectors,
        do: registration
  end

  defp handlers(registrations) do
    for %{"handler" => {module, function, 1}} <- registrations, do: {module, function}
  end

  defp diagnostics({:did_compile, _build, _started}, %{diagnostics: diagnostics}, app) do
    for {path, diagnostics} <- Enum.group_by(diagnostics, & &1.path),
        {:ok, text} <- [File.read(path)],
        into: %{} do
      document = Document.new(Document.Path.to_uri(path), text, 0)
      {document.uri, Enum.map(diagnostics, &Handlers.diagnostic(document, app, &1))}
    end
  end

  defp diagnostics({_facet, %Document{} = document}, %{diagnostics: diagnostics}, app),
    do: Enum.map(diagnostics, &Handlers.diagnostic(document, app, &1))

  defp diagnostics(_call, _result, _app), do: nil

  # Files can change while the handlers run, and the results are for the text that was built.
  defp changed?(uri, started) do
    started = System.convert_time_unit(started, :native, :second)

    not match?(
      {:ok, %{mtime: mtime}} when mtime <= started,
      uri |> Document.Path.from_uri() |> File.stat(time: :posix)
    ) or match?({:ok, %Document{dirty?: true}}, Document.Store.fetch(uri))
  end

  defp clear_diagnostics(%State{} = state, uri) do
    for {_facet, registrations} <- state.config.facets,
        %{"handler" => {module, function, 1}} <- registrations,
        do:
          Diagnostics.replace_extension_diagnostics(
            state.project,
            {state.app, {module, function}, uri},
            %{}
          )
  end
end
