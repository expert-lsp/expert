defmodule Expert.EngineApi do
  alias Engine.ExtensionHandlers
  alias Expert.EngineNode
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.CodeIntelligence
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Project

  require Logger

  def call(%Project{} = project, m, f, a \\ []) do
    project
    |> Project.node_name()
    |> :erpc.call(m, f, a)
  end

  @doc "Calls a handler in a task linked to the caller, so it stops when the caller stops."
  def call_handler(%Project{} = project, handler, request) do
    {ExtensionHandlers.Supervisor, Project.node_name(project)}
    |> Task.Supervisor.async(ExtensionHandlers, :run, [handler, request])
    |> Task.await(:infinity)
  end

  def schedule_compile(%Project{} = project, force?) do
    call(project, Engine, :schedule_compile, [force?])
  end

  def clean_and_fetch_deps(%Project{} = project) do
    call(project, Engine, :clean_and_fetch_deps, [])
  end

  def compile_document(%Project{} = project, %Document{} = document) do
    call(project, Engine, :compile_document, [document])
  end

  def analyze(%Project{} = project, %Document{} = document, opts \\ []) do
    call(project, Ast, :analyze, [document, opts])
  end

  def cursor_env(%Project{} = project, %Document{} = document, %Position{} = position) do
    call(project, Analysis, :cursor_env, [document, position])
  end

  def expand_alias(
        %Project{} = project,
        segments_or_module,
        %Analysis{} = analysis,
        %Position{} = position
      ) do
    call(project, Engine, :expand_alias, [
      segments_or_module,
      analysis,
      position
    ])
  end

  def list_modules(%Project{} = project) do
    call(project, Engine, :list_modules)
  end

  def project_apps(%Project{} = project) do
    call(project, Engine, :list_apps)
  end

  def format(%Project{} = project, %Document{} = document) do
    call(project, Engine, :format, [document])
  end

  def code_actions(
        %Project{} = project,
        %Document{} = document,
        %Range{} = range,
        diagnostics,
        kinds,
        trigger_kind,
        opts \\ []
      ) do
    call(project, Engine, :code_actions, [
      document,
      range,
      diagnostics,
      kinds,
      trigger_kind,
      opts
    ])
  end

  def resolve_code_action(
        %Project{} = project,
        %Document{} = document,
        %Range{} = range,
        module_name
      ) do
    call(project, Engine, :resolve_code_action, [document, range, module_name])
  end

  def complete(%Project{} = project, %Env{} = env) do
    Logger.info("Completion for #{inspect(env.position)}")
    call(project, Engine, :complete, [%Env{env | analysis: nil}])
  end

  def callables(%Project{} = project, path, callables) do
    call(project, Engine, :callables, [project, path, callables])
  end

  def print_atoms(%Project{} = project, names) do
    call(project, Engine, :print_atoms, [names])
  end

  def complete_struct_fields(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    call(project, Engine, :complete_struct_fields, [
      analysis,
      position
    ])
  end

  def declaration(%Project{} = project, %Document{} = document, %Position{} = position) do
    call(project, Engine, :declaration, [document, position])
  end

  def definition(%Project{} = project, %source{} = document, %Position{} = position)
      when source in [Document, Analysis] do
    call(project, Engine, :definition, [document, position])
  end

  def entity_definition(%Project{} = project, %Document{} = document, entity) do
    call(project, Engine, :entity_definition, [entity, document])
  end

  def implementation(%Project{} = project, %Document{} = document, %Position{} = position) do
    call(project, Engine, :implementation, [document, position])
  end

  def hover(%Project{} = project, %Document{} = document, %Position{} = position) do
    call(project, Engine, :hover, [document, position])
  end

  def signature_help(%Project{} = project, %Document{} = document, %Position{} = position) do
    call(project, Engine, :signature_help, [document, position])
  end

  def modules_with_prefix(%Project{} = project, prefix)
      when is_binary(prefix) or is_atom(prefix) do
    call(project, Engine, :modules_with_prefix, [prefix])
  end

  def modules_with_prefix(%Project{} = project, prefix, predicate)
      when is_binary(prefix) or is_atom(prefix) do
    call(project, Engine, :modules_with_prefix, [prefix, predicate])
  end

  def module_from_string(%Project{} = project, module_name) when is_binary(module_name) do
    call(project, Engine.Modules, :from_string, [module_name])
  end

  @spec docs(Project.t(), module()) :: {:ok, CodeIntelligence.Docs.t()} | {:error, any()}
  def docs(%Project{} = project, module, opts \\ []) when is_atom(module) do
    call(project, Engine, :docs, [module, opts])
  end

  def register_listener(%Project{} = project, listener_pid, message_types)
      when is_pid(listener_pid) and is_list(message_types) do
    call(project, Engine, :register_listener, [
      listener_pid,
      message_types
    ])
  end

  def broadcast(%Project{} = project, message) do
    call(project, Engine, :broadcast, [message])
  end

  def resolve_entity(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    call(project, Engine, :resolve_entity, [analysis, position])
  end

  def heex_template?(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    call(project, Engine.CodeIntelligence.Heex, :in_template?, [analysis, position])
  end

  def application(target, module),
    do: runtime_call(target, Engine.ApplicationCache, :application, [module])

  def available_module?(target, module),
    do: runtime_call(target, Engine.ApplicationCache, :available_module?, [module])

  def clear_application_cache(%Project{} = project),
    do: call(project, Engine.ApplicationCache, :clear, [])

  def resolve_local_call(target, %Analysis{} = analysis, %Position{} = position, name, arity) do
    runtime_call(target, Engine.Analyzer, :resolve_local_call, [analysis, position, name, arity])
  end

  def imports_at(target, %Analysis{} = analysis, %Position{} = position) do
    runtime_call(target, Engine.Analyzer, :imports_at, [analysis, position])
  end

  def exunit_module?(target, module),
    do: runtime_call(target, Engine.Modules, :exunit_module?, [module])

  def module_exports(target, module),
    do: runtime_call(target, Engine.Modules, :exports, [module])

  def runtime_versions(%Project{} = project) do
    call(project, Engine, :runtime_versions, [])
  end

  def prepare_rename(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    call(project, Engine, :prepare_rename, [analysis, position])
  end

  def rename(
        %Project{} = project,
        %Analysis{} = analysis,
        %Position{} = position,
        new_name,
        client_name
      ) do
    call(project, Engine, :rename, [
      analysis,
      position,
      new_name,
      client_name
    ])
  end

  @doc """
  Updates the rename progress with a triggered message.

  This should be called when files are changed or saved during a rename operation.
  The message is used to track which file operations have been completed.

  This function is intentionally fire-and-forget - failures don't affect
  the main document change/save flow.
  """
  def maybe_update_rename_progress(%Project{} = project, message) do
    try do
      call(project, Engine, :maybe_update_rename_progress, [message])
    rescue
      _ -> {:error, :not_in_rename_progress}
    catch
      :exit, _ -> {:error, :not_in_rename_progress}
    end
  end

  defdelegate stop(project), to: EngineNode
end
