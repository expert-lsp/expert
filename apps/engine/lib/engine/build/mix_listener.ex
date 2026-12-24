defmodule Engine.Build.MixListener do
  @moduledoc """
  A Mix listener that reloads the modules another instance of Expert compiled into the
  project's build directory.
  """
  use GenServer

  alias Engine.Compilation.Tracer
  alias Engine.Module.Loader

  def start_link(_) do
    GenServer.start_link(__MODULE__, [])
  end

  @impl GenServer
  def init(_) do
    {:ok, nil}
  end

  @impl GenServer
  def handle_info({:modules_compiled, %{app: app, os_pid: os_pid, modules_diff: diff}}, state) do
    if os_pid != System.pid() do
      compiled = diff.added ++ diff.changed
      Engine.Mix.unload_modules(compiled ++ diff.removed)
      Enum.each(compiled, &load/1)
      update_application(app, diff)
    end

    {:noreply, state}
  end

  @impl GenServer
  def handle_info(_message, state) do
    {:noreply, state}
  end

  defp load(module) do
    with {^module, binary, _path} <- :code.get_object_code(module),
         true <- Loader.ensure_loaded?(module),
         true <- function_exported?(module, :__info__, 1) do
      source = to_string(module.module_info(:compile)[:source])
      Engine.broadcast(Tracer.extract_module_updated(module, binary, source))
    end
  end

  # The other instance writes the .app file after it sends the message
  defp update_application(app, diff) do
    with {:ok, properties} <- :application.get_all_key(app) do
      modules = (properties[:modules] -- diff.removed) ++ diff.added
      :application.unload(app)
      :application.load({:application, app, Keyword.put(properties, :modules, modules)})
    end
  end
end
