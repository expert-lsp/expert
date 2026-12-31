defmodule Expert.Search.Store.State do
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  require Logger

  defstruct [
    :project,
    :backend,
    :loaded?,
    :load_status,
    :deps_roots,
    :update_buffer
  ]

  def new(%Project{} = project, backend) do
    %__MODULE__{
      backend: backend,
      project: project,
      loaded?: false,
      load_status: :not_loaded,
      update_buffer: %{},
      deps_roots: deps_roots(project)
    }
  end

  def drop(%__MODULE__{} = state), do: state.backend.drop(state.project)

  def destroy(%__MODULE__{} = state) do
    with :ok <- state.backend.destroy(state.project) do
      {:ok,
       %__MODULE__{
         state
         | loaded?: false,
           load_status: :not_loaded,
           update_buffer: %{}
       }}
    end
  end

  def load(%__MODULE__{loaded?: true} = state), do: {:ok, :loaded, state}

  def load(%__MODULE__{loaded?: false} = state) do
    case state.backend.new(state.project) do
      {:ok, backend_result} ->
        case state.backend.prepare(backend_result) do
          {:ok, :empty} ->
            Logger.info("backend reports empty")
            {:ok, :empty, %__MODULE__{state | loaded?: true, load_status: :empty}}

          {:ok, :stale} ->
            Logger.info("backend reports stale")
            {:ok, :stale, %__MODULE__{state | loaded?: true, load_status: :stale}}

          error ->
            Logger.error("Could not initialize index due to #{inspect(error)}")
            error
        end

      error ->
        Logger.error("Could not initialize index backend due to #{inspect(error)}")
        error
    end
  end

  def replace(%__MODULE__{} = state, replacement) do
    with {:ok, result} <- state.backend.replace_all(state.project, replacement),
         :ok <- maybe_sync(state) do
      {:ok, result, %__MODULE__{state | loaded?: true, load_status: :ready}}
    end
  end

  def insert(%__MODULE__{} = state, entries) do
    with :ok <- state.backend.insert(state.project, entries),
         :ok <- maybe_sync(state) do
      {:ok, %__MODULE__{state | loaded?: true, load_status: :ready}}
    end
  end

  def exact(%__MODULE__{loaded?: false}, _subject, _constraints), do: {:error, :loading}

  def exact(%__MODULE__{} = state, subject, constraints) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)

    case state.backend.find_by_subject(state.project, subject, type, subtype) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def exact_many(%__MODULE__{loaded?: false}, _subjects, _constraints), do: {:error, :loading}

  def exact_many(%__MODULE__{} = state, subjects, constraints) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)

    case state.backend.find_by_subjects(state.project, subjects, type, subtype) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def by_caller(%__MODULE__{loaded?: false}, _caller, _path, _constraints), do: {:error, :loading}

  def by_caller(%__MODULE__{} = state, caller, path, constraints) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)

    case state.backend.find_by_caller(state.project, caller, path, type, subtype) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def prefix(%__MODULE__{loaded?: false}, _prefix, _constraints), do: {:error, :loading}

  def prefix(%__MODULE__{} = state, prefix, constraints) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)

    case state.backend.find_by_prefix(state.project, prefix, type, subtype) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def module_names(%__MODULE__{loaded?: false}, _prefix), do: {:error, :loading}

  def module_names(%__MODULE__{} = state, prefix) do
    case state.backend.find_module_names(state.project, prefix) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def in_module(%__MODULE__{loaded?: false}, _module, _prefix), do: {:error, :loading}

  def in_module(%__MODULE__{} = state, module, prefix) do
    case state.backend.find_in_module(state.project, module, prefix) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def fuzzy(%__MODULE__{loaded?: false}, _subject, _constraints), do: {:error, :loading}

  def fuzzy(%__MODULE__{} = state, term, constraints) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)

    if subtype in [:_, :definition] do
      case state.backend.search_definitions(state.project, term, type, state.deps_roots) do
        l when is_list(l) -> {:ok, l}
        error -> error
      end
    else
      {:ok, []}
    end
  end

  def all(%__MODULE__{loaded?: false}, _), do: {:error, :loading}

  def all(%__MODULE__{} = state, constraints) do
    type = Keyword.get(constraints, :type, :_)
    subtype = Keyword.get(constraints, :subtype, :_)
    paths = Keyword.get(constraints, :paths, :_)

    case all_entries(state, paths, type, subtype) do
      {:error, _} = error -> error
      entries -> {:ok, entries}
    end
  end

  defp all_entries(state, :_, type, subtype) do
    state.backend.find_by_subject(state.project, :_, type, subtype)
  end

  defp all_entries(state, paths, type, subtype) when is_list(paths) do
    state.backend.find_by_paths(state.project, paths, type, subtype)
  end

  def path_to_ids(%__MODULE__{} = state) do
    state.backend.path_to_ids(state.project)
  end

  def modules(%__MODULE__{} = state) do
    state.backend.modules(state.project)
  end

  def replace_modules(%__MODULE__{} = state, modules) do
    with :ok <- state.backend.replace_modules(state.project, modules) do
      maybe_sync(state)
    end
  end

  def update_modules(%__MODULE__{} = state, modules, paths_to_clear) do
    with :ok <- state.backend.update_modules(state.project, modules, paths_to_clear) do
      maybe_sync(state)
    end
  end

  def resolve_mfa(%__MODULE__{} = state, module, function, arity) do
    mfa = Forge.Formats.mfa(module, function, arity)

    case exact(state, mfa, subtype: :definition) do
      {:ok,
       [
         %Entry{
           type: {:function, :delegate},
           metadata: %{
             original_module: original_module,
             original_function: original_function,
             original_arity: original_arity
           }
         }
         | _
       ]} ->
        {original_module, original_function, original_arity}

      {:ok, [%Entry{type: {:function, :delegate}, metadata: %{original_mfa: original_mfa}} | _]} ->
        case Forge.Code.parse_mfa(original_mfa) do
          {_module, _function, _arity} = target -> target
          nil -> {module, function, arity}
        end

      _ ->
        {module, function, arity}
    end
  end

  def siblings(%__MODULE__{loaded?: false}, _entry), do: {:error, :loading}

  def siblings(%__MODULE__{} = state, entry) do
    case state.backend.siblings(state.project, entry) do
      l when is_list(l) -> {:ok, l}
      error -> error
    end
  end

  def parent(%__MODULE__{loaded?: false}, _entry), do: {:error, :loading}

  def parent(%__MODULE__{} = state, entry) do
    case state.backend.parent(state.project, entry) do
      %Entry{} = entry -> {:ok, entry}
      error -> error
    end
  end

  def buffer_updates(%__MODULE__{} = state, path, entries) do
    %__MODULE__{state | update_buffer: Map.put(state.update_buffer, path, entries)}
  end

  def drop_buffered_updates(%__MODULE__{} = state), do: %__MODULE__{state | update_buffer: %{}}

  def flush_buffered_updates(%__MODULE__{update_buffer: buffer} = state)
      when map_size(buffer) == 0 do
    maybe_sync(state)
    {:ok, state}
  end

  def flush_buffered_updates(%__MODULE__{} = state) do
    result =
      Enum.reduce_while(state.update_buffer, state, fn {path, entries}, state ->
        case update_nosync(state, path, entries) do
          {:ok, new_state} -> {:cont, new_state}
          error -> {:halt, error}
        end
      end)

    with %__MODULE__{} = state <- result,
         :ok <- maybe_sync(state) do
      {:ok, drop_buffered_updates(state)}
    end
  end

  def update_nosync(%__MODULE__{} = state, path, entries) do
    with {:ok, _deleted_ids} <- update_path(state, path, entries) do
      {:ok, %__MODULE__{state | loaded?: true, load_status: :ready}}
    end
  end

  defp update_path(%__MODULE__{} = state, path, :deleted),
    do: state.backend.delete_by_path(state.project, path)

  defp update_path(%__MODULE__{} = state, path, entries),
    do: state.backend.apply_index_update(state.project, entries, [path])

  def apply_index_update(
        %__MODULE__{} = state,
        update,
        paths_to_clear
      )
      when is_function(update, 1) and is_list(paths_to_clear) do
    with {:ok, _deleted_ids, result} <-
           state.backend.apply_index_update(state.project, update, paths_to_clear),
         :ok <- maybe_sync(state) do
      {:ok, result, %__MODULE__{state | loaded?: true, load_status: :ready}}
    end
  end

  def apply_index_update(
        %__MODULE__{} = state,
        updated_entries,
        paths_to_clear
      )
      when is_list(updated_entries) and is_list(paths_to_clear) do
    with {:ok, _deleted_ids} <-
           state.backend.apply_index_update(state.project, updated_entries, paths_to_clear),
         :ok <- maybe_sync(state) do
      {:ok, %__MODULE__{state | loaded?: true, load_status: :ready}}
    end
  end

  defp maybe_sync(%__MODULE__{} = state) do
    if function_exported?(state.backend, :sync, 1),
      do: state.backend.sync(state.project),
      else: :ok
  end

  defp deps_roots(%Project{kind: :mix} = project) do
    [Project.root_path(project), "**", "mix.exs"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.map(fn relative_mix_path ->
      relative_mix_path
      |> Path.absname()
      |> Path.dirname()
      |> Path.join("deps")
    end)
    |> Enum.filter(&File.exists?/1)
  end

  defp deps_roots(_), do: []
end
