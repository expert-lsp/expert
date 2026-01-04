defmodule Engine do
  @moduledoc """
  The remote control boots another elixir application in a separate VM, injects
  the remote control application into it and allows the language server to execute tasks in the
  context of the remote VM.
  """

  alias Engine.Api.Proxy
  alias Engine.CodeAction
  alias Engine.CodeIntelligence
  alias Engine.Progress
  alias Forge.Project

  @excluded_apps [:patch, :nimble_parsec]
  @allowed_apps [:engine | Mix.Project.deps_apps()] -- @excluded_apps

  def required_apps, do: [:elixir, :mix, :logger, :kernel, :stdlib | @allowed_apps]

  defdelegate schedule_compile(force?), to: Proxy

  defdelegate compile_document(document), to: Proxy

  defdelegate format(document), to: Proxy

  defdelegate broadcast(message), to: Proxy

  defdelegate clean_and_fetch_deps, to: Proxy

  defdelegate expand_alias(segments_or_module, analysis, position), to: Engine.Analyzer

  defdelegate list_modules, to: :code, as: :all_available

  defdelegate code_actions(document, range, diagnostics, kinds, trigger_kind, opts),
    to: CodeAction,
    as: :for_range

  defdelegate resolve_code_action(document, range, module_name),
    to: CodeAction,
    as: :resolve_refactor

  defdelegate complete(env), to: Engine.Completion, as: :elixir_sense_expand

  defdelegate callables(project, path, callables), to: Engine.Completion

  defdelegate print_atoms(names), to: Engine.Completion

  defdelegate complete_struct_fields(analysis, position),
    to: Engine.Completion,
    as: :struct_fields

  defdelegate declaration(document, position), to: CodeIntelligence.Declaration

  defdelegate definition(document, position), to: CodeIntelligence.Definition

  defdelegate implementation(document, position),
    to: CodeIntelligence.Implementations,
    as: :implementations

  defdelegate hover(document, position), to: CodeIntelligence.Hover

  defdelegate signature_help(document, position),
    to: CodeIntelligence.SignatureHelp,
    as: :signature

  defdelegate modules_with_prefix(prefix), to: Engine.Modules, as: :with_prefix

  defdelegate modules_with_prefix(prefix, predicate), to: Engine.Modules, as: :with_prefix

  defdelegate docs(module, opts \\ []), to: CodeIntelligence.Docs, as: :for_module

  defdelegate register_listener(listener_pid, message_types), to: Engine.Dispatch

  defdelegate resolve_entity(analysis, position), to: CodeIntelligence.Entity, as: :resolve

  defdelegate runtime_versions, to: Forge.VM.Versions, as: :current

  defdelegate prepare_rename(analysis, position), to: Engine.CodeMod.Rename, as: :prepare

  defdelegate rename(analysis, position, new_name), to: Engine.CodeMod.Rename

  defdelegate entity_definition(entity, document), to: CodeIntelligence.Definition

  defdelegate prepare_rename(analysis, position), to: Engine.CodeMod.Rename, as: :prepare

  defdelegate rename(analysis, position, new_name, client_name), to: Engine.CodeMod.Rename

  defdelegate maybe_update_rename_progress(triggered_message),
    to: Engine.Commands.Rename,
    as: :update_progress

  def list_apps do
    for {app, _, _} <- :application.loaded_applications(),
        not Forge.Namespace.Module.prefixed?(app),
        do: app
  end

  def ensure_apps_started(token \\ Progress.noop_token()) do
    apps_to_start = [:elixir, :runtime_tools | @allowed_apps]

    result =
      Enum.reduce_while(apps_to_start, :ok, fn app_name, _ ->
        Progress.report(token, message: "Starting #{app_name}...")

        case :application.ensure_all_started(app_name) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

    with :ok <- result do
      Progress.report(token, message: "Loading engine modules...")
      ensure_modules_loaded()
    end
  end

  # Compiling a dependency prunes the code paths to the dependency's own
  # deps, which removes the engine's paths from the code server. Any engine
  # module that isn't already resident becomes unloadable during that window,
  # so all engine modules are loaded up front.
  def ensure_modules_loaded do
    for app <- @allowed_apps,
        {:ok, modules} <- [:application.get_key(app, :modules)] do
      :code.ensure_modules_loaded(modules)
    end

    :ok
  end

  def with_lock(lock_type, func) do
    :global.trans({lock_type, self()}, func, [Node.self()])
  end

  def project_node? do
    !!:persistent_term.get({__MODULE__, :project}, false)
  end

  def get_project do
    :persistent_term.get({__MODULE__, :project}, nil)
  end

  def set_project(%Project{} = project) do
    :persistent_term.put({__MODULE__, :project}, project)
  end

  def get_manager_node do
    :persistent_term.get({__MODULE__, :manager_node}, nil)
  end

  def set_manager_node(node) when is_atom(node) do
    :persistent_term.put({__MODULE__, :manager_node}, node)
  end
end
