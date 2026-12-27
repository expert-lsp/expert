defmodule Expert.Search.Store.Backends.Sqlite do
  @behaviour Expert.Search.Store.Backend

  use GenServer

  alias Expert.Protocol.Conversions
  alias Expert.Search.Store.Backend
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  require Entry
  require Logger

  @schema_version 14
  @database_file "source.index.sqlite3"
  @slow_query_threshold_ms 500
  # NOTE(doorgan): SQLite has a variable limit of 32766. Entry batches use 8 params
  # per entry. 4000 entries per batch is 32000 params per batch, below SQLite's
  # limit.
  @sqlite_variable_limit 32_766
  @insert_batch_size 4_000
  @search_limit 256
  @file_id_of_path "(SELECT id FROM files WHERE path = ?)"
  @entries_select """
  SELECT
    defs.id,
    files.path,
    modules.text || names.text,
    defs.caller,
    types.type,
    defs.block_id,
    def_blobs.entry
  FROM defs
  JOIN def_blobs ON def_blobs.entry_key = defs.entry_key
  JOIN files ON files.id = defs.file_id
  JOIN types ON types.id = defs.type_id
  JOIN names AS modules ON modules.id = defs.module_id
  JOIN names ON names.id = defs.name_id
  """
  @refs_select """
  SELECT files.path, modules.text, names.text, types.type, callers.text, refs.occurrences
  FROM refs
  JOIN files ON files.id = refs.file_id
  JOIN types ON types.id = refs.type_id
  JOIN names AS modules ON modules.id = refs.module_id
  JOIN names ON names.id = refs.name_id
  LEFT JOIN names AS callers ON callers.id = refs.caller_id
  """
  @name_id "(SELECT id FROM names WHERE text = ?)"
  @busy_timeout_ms Application.compile_env(:expert, :search_store_sqlite_busy_timeout_ms, 5_000)

  defmodule State do
    defstruct [:conn, :database_path, :project, :runtime_versions, :names]
  end

  @impl Backend
  def new(%Project{} = project) do
    case Process.whereis(name(project)) do
      nil -> {:error, :not_started}
      pid -> {:ok, pid}
    end
  end

  @impl Backend
  def prepare(pid), do: GenServer.call(pid, :prepare, :infinity)

  @impl Backend
  def sync(%Project{} = project), do: GenServer.call(name(project), :sync, :infinity)

  @impl Backend
  def insert(%Project{} = project, entries) do
    GenServer.call(name(project), {:insert, entries}, :infinity)
  end

  @impl Backend
  def drop(%Project{} = project), do: GenServer.call(name(project), :drop, :infinity)

  @impl Backend
  def destroy(%Project{} = project) do
    if pid = Process.whereis(name(project)) do
      GenServer.call(pid, :destroy, :infinity)
    else
      :ok
    end
  end

  def destroy_all(%Project{} = project), do: project |> root_path() |> File.rm_rf!()

  @impl Backend
  def path_to_ids(%Project{} = project) do
    GenServer.call(name(project), :path_to_ids, :infinity)
  end

  @impl Backend
  def modules(%Project{} = project), do: GenServer.call(name(project), :modules, :infinity)

  @impl Backend
  def replace_modules(%Project{} = project, modules) do
    GenServer.call(name(project), {:replace_modules, modules}, :infinity)
  end

  @impl Backend
  def update_modules(%Project{} = project, modules, paths_to_clear) do
    GenServer.call(name(project), {:update_modules, modules, paths_to_clear}, :infinity)
  end

  @impl Backend
  def search_definitions(%Project{} = project, term, type, excluded_roots) do
    GenServer.call(
      name(project),
      {:search_definitions, term, type, excluded_roots},
      :infinity
    )
  end

  @impl Backend
  def replace_all(%Project{} = project, entries) when is_list(entries) do
    replacement = fn write_batch ->
      with :ok <- write_batch.([encode_batch(entries)]) do
        {:ok, :ok}
      end
    end

    case replace_all(project, replacement) do
      {:ok, :ok} -> :ok
      {:error, _reason} = error -> error
    end
  end

  def replace_all(%Project{} = project, replacement) when is_function(replacement, 1) do
    GenServer.call(name(project), {:replace_all, replacement}, :infinity)
  end

  @impl Backend
  def apply_index_update(%Project{} = project, updated_entries, paths_to_clear) do
    GenServer.call(
      name(project),
      {:apply_index_update, updated_entries, paths_to_clear},
      :infinity
    )
  end

  def apply_index_update(pid_or_name, updated_entries, paths_to_clear) do
    GenServer.call(
      pid_or_name,
      {:apply_index_update, updated_entries, paths_to_clear},
      :infinity
    )
  end

  @impl Backend
  def delete_by_path(%Project{} = project, path) do
    GenServer.call(name(project), {:delete_by_path, path}, :infinity)
  end

  @impl Backend
  def find_by_subject(%Project{} = project, subject, type, subtype) do
    GenServer.call(name(project), {:find_by_subject, subject, type, subtype}, :infinity)
  end

  @impl Backend
  def find_by_subjects(%Project{} = project, subjects, type, subtype) when is_list(subjects) do
    GenServer.call(name(project), {:find_by_subjects, subjects, type, subtype}, :infinity)
  end

  @impl Backend
  def find_by_caller(%Project{} = project, caller, path, type, subtype)
      when is_binary(caller) and is_binary(path) do
    GenServer.call(name(project), {:find_by_caller, caller, path, type, subtype}, :infinity)
  end

  @impl Backend
  def find_by_prefix(%Project{} = project, prefix, type, subtype) do
    GenServer.call(name(project), {:find_by_prefix, prefix, type, subtype}, :infinity)
  end

  @impl Backend
  def find_module_names(%Project{} = project, prefix) do
    GenServer.call(name(project), {:find_module_names, prefix}, :infinity)
  end

  @impl Backend
  def find_in_module(%Project{} = project, module, prefix) do
    GenServer.call(name(project), {:find_in_module, module, prefix}, :infinity)
  end

  @impl Backend
  def find_by_ids(%Project{} = project, ids, type, subtype) do
    GenServer.call(name(project), {:find_by_ids, ids, type, subtype}, :infinity)
  end

  @impl Backend
  def find_by_paths(%Project{} = project, paths, type, subtype) when is_list(paths) do
    GenServer.call(name(project), {:find_by_paths, paths, type, subtype}, :infinity)
  end

  @impl Backend
  def structure_for_path(%Project{} = project, path) do
    GenServer.call(name(project), {:structure_for_path, path}, :infinity)
  end

  @impl Backend
  def siblings(%Project{} = project, %Entry{} = entry) do
    GenServer.call(name(project), {:siblings, entry}, :infinity)
  end

  @impl Backend
  def parent(%Project{} = project, %Entry{} = entry) do
    GenServer.call(name(project), {:parent, entry}, :infinity)
  end

  def start_link(%Project{} = project), do: start_link(project, [])

  def start_link(%Project{} = project, opts) when is_list(opts) do
    gen_server_opts =
      case Keyword.get(opts, :name, name(project)) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, [project, opts], gen_server_opts)
  end

  def child_spec(%Project{} = project) do
    %{id: {__MODULE__, Project.unique_name(project)}, start: {__MODULE__, :start_link, [project]}}
  end

  def child_spec([%Project{} = project | opts]) when is_list(opts) do
    %{
      id: {__MODULE__, Project.unique_name(project)},
      start: {__MODULE__, :start_link, [project, opts]}
    }
  end

  def name(%Project{} = project), do: :"#{Project.unique_name(project)}::search_sqlite_backend"

  def database_path(%Project{} = project, runtime_versions) do
    project
    |> root_path(runtime_versions)
    |> Path.join(@database_file)
  end

  if Mix.env() == :test do
    def root_path(%Project{} = project) do
      Project.workspace_path(project, ["indexes", "sqlite", to_string(Project.entropy(project))])
    end
  else
    def root_path(%Project{} = project),
      do: Project.workspace_path(project, ["indexes", "sqlite"])
  end

  def root_path(%Project{} = project, runtime_versions) do
    Path.join([root_path(project), runtime_versions.erlang, runtime_versions.elixir])
  end

  @impl GenServer
  def init([%Project{} = project, opts]) do
    Process.flag(:fullsweep_after, 5)

    runtime_versions = runtime_versions(project, opts)
    database_path = database_path(project, runtime_versions)

    {:ok,
     %State{
       database_path: database_path,
       project: project,
       runtime_versions: runtime_versions,
       # We store names in an ets cache for the duration of the index run so we avoid
       # running INSERT OR IGNORE thousands of times
       names: :ets.new(:names, [:set, :private])
     }}
  end

  @impl GenServer
  def handle_call(:prepare, _from, %State{} = state) do
    {reply, new_state} = prepare_database(state)
    {:reply, reply, new_state}
  end

  def handle_call(:sync, _from, %State{} = state) do
    {:reply, sync_database(state), state}
  end

  def handle_call(:drop, _from, %State{} = state), do: reply(do_drop(state), state)

  def handle_call({:insert, entries}, _from, %State{} = state),
    do: reply(do_insert(state, entries), state)

  def handle_call(:path_to_ids, _from, %State{} = state),
    do: reply(do_path_to_ids(state), state)

  def handle_call(:modules, _from, %State{} = state), do: reply(do_modules(state), state)

  def handle_call({:replace_modules, modules}, _from, %State{} = state),
    do: reply(do_replace_modules(state, modules), state)

  def handle_call({:update_modules, modules, paths_to_clear}, _from, %State{} = state),
    do: reply(do_update_modules(state, modules, paths_to_clear), state)

  def handle_call(
        {:search_definitions, term, type, excluded_roots},
        _from,
        %State{} = state
      ),
      do: reply(do_search_definitions(state, term, type, excluded_roots), state)

  def handle_call({:replace_all, replacement}, _from, %State{} = state),
    do: reply(do_replace_all(state, replacement), state)

  def handle_call(
        {:apply_index_update, updated_entries, paths_to_clear},
        _from,
        %State{} = state
      ) do
    reply(do_apply_index_update(state, updated_entries, paths_to_clear), state)
  end

  def handle_call({:delete_by_path, path}, _from, %State{} = state),
    do: reply(do_delete_by_path(state, path), state)

  def handle_call({:find_by_subject, subject, type, subtype}, _from, %State{} = state),
    do: reply(do_find_by_subject(state, subject, type, subtype), state)

  def handle_call({:find_by_subjects, subjects, type, subtype}, _from, %State{} = state),
    do: reply(do_find_by_subjects(state, subjects, type, subtype), state)

  def handle_call({:find_by_caller, caller, path, type, subtype}, _from, %State{} = state),
    do: reply(do_find_by_caller(state, caller, path, type, subtype), state)

  def handle_call({:find_by_prefix, prefix, type, subtype}, _from, %State{} = state),
    do: reply(do_find_by_prefix(state, prefix, type, subtype), state)

  def handle_call({:find_module_names, prefix}, _from, %State{} = state),
    do: reply(do_find_module_names(state, prefix), state)

  def handle_call({:find_in_module, module, prefix}, _from, %State{} = state),
    do: reply(do_find_in_module(state, module, prefix), state)

  def handle_call({:find_by_ids, ids, type, subtype}, _from, %State{} = state),
    do: reply(do_find_by_ids(state, ids, type, subtype), state)

  def handle_call({:find_by_paths, paths, type, subtype}, _from, %State{} = state),
    do: reply(do_find_by_paths(state, paths, type, subtype), state)

  def handle_call({:structure_for_path, path}, _from, %State{} = state),
    do: reply(do_structure_for_path(state, path), state)

  def handle_call({:siblings, entry}, _from, %State{} = state),
    do: reply(do_siblings(state, entry), state)

  def handle_call({:parent, entry}, _from, %State{} = state),
    do: reply(do_parent(state, entry), state)

  def handle_call(:destroy, _from, %State{} = state) do
    case reset_database_schema(state) do
      {:ok, _status} -> reply(:ok, state)
      {:error, _} = error -> reply(error, state)
    end
  end

  @impl GenServer
  def terminate(_reason, %State{} = state) do
    close_database(state)
    state
  end

  def do_drop(%State{}), do: :ok

  def do_insert(%State{} = state, entries) when is_list(entries) do
    transaction(state, fn ->
      insert_batches(state, [encode_batch(entries)])
    end)
  end

  def do_path_to_ids(%State{} = state) do
    case query(state, "SELECT path, max_id FROM files WHERE max_id IS NOT NULL") do
      {:ok, rows} -> Map.new(rows, fn [path, id] -> {path, id} end)
      {:error, _} = error -> error
    end
  end

  def do_modules(%State{} = state) do
    case query(state, "SELECT path, module FROM modules") do
      {:ok, rows} ->
        Enum.map(rows, fn [path, module_blob] ->
          {module, application, exports} = decode_term(module_blob)
          {path, module, application, exports}
        end)

      {:error, _} = error ->
        error
    end
  end

  def do_replace_modules(%State{} = state, modules) do
    transaction(state, fn ->
      with :ok <- exec(state, "DELETE FROM modules") do
        insert_modules(state, modules)
      end
    end)
  end

  def do_update_modules(%State{} = state, modules, paths_to_clear) do
    transaction(state, fn ->
      with :ok <- delete_path_rows(state, "modules", paths_to_clear) do
        insert_modules(state, modules)
      end
    end)
  end

  def do_search_definitions(%State{} = state, term, type, excluded_roots) do
    # A term with a dot is a qualified name, so we compare it with the whole subject.
    searched =
      if String.contains?(term, "."), do: "modules.text || names.text", else: "names.text"

    literal = escape_like(term)
    last_segment = "%." <> literal
    function_name = literal <> "/%"
    in_order = term |> String.graphemes() |> Enum.map_join("%", &escape_like/1)

    {clauses, args} =
      add_type_constraint(["#{searched} LIKE ? ESCAPE '\\'"], ["%" <> in_order <> "%"], type)

    root_clauses = Enum.map(excluded_roots, fn _root -> "instr(files.path, ?) <> 1" end)

    sql = """
    SELECT defs.id
    FROM defs
    JOIN names ON names.id = defs.name_id
    JOIN names AS modules ON modules.id = defs.module_id
    JOIN files ON files.id = defs.file_id
    WHERE #{Enum.join(clauses ++ root_clauses, " AND ")}
    ORDER BY
      CASE
        -- for "cart": LIKE 'cart' OR LIKE '%.cart' OR LIKE 'cart/%'
        WHEN #{searched} LIKE ? ESCAPE '\\'
          OR #{searched} LIKE ? ESCAPE '\\'
          OR #{searched} LIKE ? ESCAPE '\\' THEN 0
        -- for "cart": LIKE '%cart%'
        WHEN #{searched} LIKE ? ESCAPE '\\' THEN 1
        -- for "cart": LIKE 'c%a%r%t%' OR LIKE '%.c%a%r%t%'
        WHEN #{searched} LIKE ? ESCAPE '\\' OR #{searched} LIKE ? ESCAPE '\\' THEN 2
        ELSE 3
      END,
      length(#{searched}),
      #{searched},
      modules.text,
      defs.id
    LIMIT #{@search_limit}
    """

    segment_start = in_order <> "%"

    rank_args = [
      literal,
      last_segment,
      function_name,
      "%" <> literal <> "%",
      segment_start,
      "%." <> segment_start
    ]

    case query(state, sql, args ++ excluded_roots ++ rank_args) do
      {:ok, rows} -> do_find_by_ids(state, Enum.map(rows, &hd/1), type, :definition)
      {:error, _} = error -> error
    end
  end

  defp escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  def do_replace_all(%State{} = state, replacement) when is_function(replacement, 1) do
    with {:ok, result} <- transaction(state, fn -> replace_entries(state, replacement) end),
         :ok <- exec(state, "PRAGMA optimize = 0x10002") do
      {:ok, result}
    end
  end

  defp replace_entries(%State{} = state, replacement) do
    with :ok <- drop_indexes(state),
         :ok <- exec(state, "DELETE FROM def_blobs"),
         :ok <- exec(state, "DELETE FROM defs"),
         :ok <- exec(state, "DELETE FROM refs"),
         :ok <- exec(state, "DELETE FROM files"),
         :ok <- exec(state, "DELETE FROM types"),
         :ok <- exec(state, "DELETE FROM names"),
         :ok <- exec(state, "DELETE FROM structures"),
         :ok <- exec(state, "DELETE FROM integrations"),
         {:ok, result} <- replacement.(fn batches -> insert_batches(state, batches) end),
         :ok <- create_indexes(state) do
      {:ok, result}
    end
  end

  def do_apply_index_update(%State{} = state, update, paths_to_clear)
      when is_function(update, 1) and is_list(paths_to_clear) do
    transaction(state, fn ->
      with {:ok, deleted_ids} <- delete_entries_for_paths(state, paths_to_clear, :all),
           :ok <- delete_path_rows(state, "structures", paths_to_clear),
           {:ok, result} <- update.(fn batches -> insert_batches(state, batches) end) do
        {:ok, deleted_ids, result}
      end
    end)
  end

  def do_apply_index_update(%State{} = state, updated_entries, paths_to_clear)
      when is_list(updated_entries) and is_list(paths_to_clear) do
    paths = affected_paths(updated_entries, paths_to_clear)

    if paths == [] do
      {:ok, []}
    else
      commit_index_update(state, updated_entries, paths)
    end
  end

  # An update comes from the source of its paths, so the rows of their beams stay.
  defp commit_index_update(%State{} = state, updated_entries, paths) do
    transaction(state, fn ->
      with {:ok, deleted_ids} <- delete_entries_for_paths(state, paths, :source),
           :ok <- delete_path_rows(state, "structures", paths),
           :ok <- insert_batches(state, [encode_batch(updated_entries)]) do
        {:ok, deleted_ids}
      end
    end)
  end

  def do_delete_by_path(%State{} = state, path) do
    transaction(state, fn ->
      with {:ok, ids_to_delete} <- delete_entries_for_paths(state, [path], :all),
           :ok <- delete_path_rows(state, "structures", [path]) do
        {:ok, ids_to_delete}
      end
    end)
  end

  # A sigil can be imported from any module, so its uses are found by name alone.
  def do_find_by_subject(%State{} = state, {:name, name}, type, :reference) do
    find(state, {:name, name}, type, :reference)
  end

  def do_find_by_subject(%State{} = state, subject, type, subtype) do
    selector = if subject == :_, do: :all, else: {:subject, subject_key(subject)}
    find(state, selector, type, subtype)
  end

  def do_find_by_subjects(%State{} = state, subjects, type, subtype) when is_list(subjects) do
    result =
      subjects
      |> Enum.map(&subject_key/1)
      |> Enum.uniq()
      # each subject is three arguments in the refs query: its module, its name
      # and the module of calls to it, and four in the defs query
      |> Stream.chunk_every(div(query_chunk_size(type, subtype), 4))
      |> Enum.reduce_while([], fn subjects, batches ->
        case find(state, {:subjects, subjects}, type, subtype) do
          entries when is_list(entries) -> {:cont, [entries | batches]}
          {:error, _} = error -> {:halt, error}
        end
      end)

    case result do
      {:error, _} = error -> error
      batches -> batches |> Enum.reverse() |> List.flatten()
    end
  end

  def do_find_by_caller(%State{} = state, caller, path, type, subtype) do
    find(state, {:caller, caller, path}, type, subtype)
  end

  def do_find_by_prefix(%State{} = state, prefix, type, subtype) do
    selector = if prefix == :_, do: :all, else: {:prefix, subject_key(prefix)}
    find(state, selector, type, subtype)
  end

  def do_find_module_names(%State{} = state, prefix) do
    {clause, args} = starts_with("names.text", prefix)
    hint = prefix |> String.split(".") |> List.last()
    parent_length = String.length(prefix) - String.length(hint)

    # Start from `names` only when a prefix narrows it down
    tables =
      if prefix == "", do: "defs CROSS JOIN names", else: "names CROSS JOIN defs"

    sql = """
    SELECT DISTINCT substr(names.text, 1, ?1 + instr(substr(names.text, ?1 + 1) || '.', '.') - 1)
    FROM #{tables} ON names.id = defs.name_id
    WHERE module_id = #{@name_id} AND type_id = (SELECT id FROM types WHERE type = ?) AND #{clause}
    """

    with {:ok, rows} <- query(state, sql, [parent_length, "", blob(:module) | args]),
         do: Enum.map(rows, fn [name] -> name end)
  end

  def do_find_in_module(%State{} = state, module, prefix) do
    {clause, args} = starts_with("names.text", prefix)

    state
    |> query_entries("WHERE module_id = #{@name_id} AND #{clause}", [module <> "." | args])
    |> entries_result()
  end

  defp find(%State{} = state, selector, type, subtype) do
    Enum.reduce_while(tables_for(subtype), [], fn table, found ->
      case table_entries(state, table, selector, type) do
        entries when is_list(entries) -> {:cont, found ++ entries}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp tables_for(:_), do: [:defs, :refs]
  defp tables_for(:definition), do: [:defs]
  defp tables_for(:reference), do: [:refs]
  defp tables_for(:integration), do: [:integrations]
  defp tables_for(_other), do: []

  defp table_entries(%State{} = state, :defs, selector, type) do
    {clauses, args} = defs_constraint(selector)
    {clauses, args} = add_type_constraint(clauses, args, type)
    state |> query_entries(where_clause(Enum.join(clauses, " AND ")), args) |> entries_result()
  end

  # `refs` also filters the decoded rows with `selector`, since a prefix whose
  # last byte cannot be incremented has no upper bound in SQL.
  defp table_entries(%State{} = state, :refs, selector, type) do
    {clauses, args} = refs_constraint(selector)
    {clauses, args} = refs_type_constraint(clauses, args, type)
    where = where_clause(Enum.join(clauses, " AND "))

    case refs_result(state, query_refs(state, where, args)) do
      entries when is_list(entries) -> Enum.filter(entries, selected?(selector, type))
      {:error, _} = error -> error
    end
  end

  defp table_entries(%State{} = state, :integrations, selector, type) do
    {clauses, args} = integrations_constraint(selector)
    where = where_clause(Enum.join(clauses, " AND "))

    case query(state, "SELECT entry FROM integrations #{where}", args) do
      {:ok, rows} ->
        rows
        |> Enum.map(fn [entry] -> decode_term(entry) end)
        |> Enum.filter(selected?(selector, type))

      {:error, _} = error ->
        error
    end
  end

  defp defs_constraint(:all), do: {[], []}
  # Functions are stored as a module and a name and everything else whole. A
  # subject doesn't say which it is, so we look for both.
  defp defs_constraint({:subject, key}) do
    {module, name} = split_subject(key)

    {["(module_id, name_id) IN (VALUES (#{@name_id}, #{@name_id}), (#{@name_id}, #{@name_id}))"],
     [module, name, "", key]}
  end

  defp defs_constraint({:subjects, keys}) do
    pairs = Enum.flat_map(keys, &[split_subject(&1), {"", &1}])
    {[in_pairs(pairs)], Enum.flat_map(pairs, &Tuple.to_list/1)}
  end

  defp defs_constraint({:prefix, prefix}), do: prefix_constraint(prefix)

  defp defs_constraint({:caller, caller, path}),
    do: {["caller = ? AND file_id = #{@file_id_of_path}"], [caller, path]}

  defp defs_constraint({:paths, paths}), do: paths_constraint(paths)

  defp integrations_constraint(:all), do: {[], []}
  defp integrations_constraint({:subject, key}), do: {["subject = ?"], [key]}

  defp integrations_constraint({:subjects, keys}),
    do: {["subject IN (#{placeholders(keys)})"], keys}

  defp integrations_constraint({:prefix, prefix}) do
    {clause, args} = starts_with("subject", prefix)
    {[clause], args}
  end

  defp integrations_constraint({:paths, paths}), do: paths_constraint(paths)

  defp refs_type_constraint(clauses, args, :module) do
    clause = "type_id IN (SELECT id FROM types WHERE type IN (?, ?))"
    {clauses ++ [clause], args ++ [blob(:module), blob({:function, :usage})]}
  end

  defp refs_type_constraint(clauses, args, type), do: add_type_constraint(clauses, args, type)

  defp refs_constraint(:all), do: {[], []}
  defp refs_constraint({:name, name}), do: {["name_id = #{@name_id}"], [name]}

  defp refs_constraint({:subject, key}) do
    {module, name} = split_subject(key)

    {["((module_id = #{@name_id} AND name_id = #{@name_id}) OR module_id = #{@name_id})"],
     [module, name, key <> "."]}
  end

  defp refs_constraint({:subjects, keys}) do
    pairs = Enum.map(keys, &split_subject/1)
    modules = Enum.map(keys, &(&1 <> "."))

    {[
       "(#{in_pairs(pairs)} OR module_id IN (SELECT id FROM names WHERE text IN (#{placeholders(modules)})))"
     ], Enum.flat_map(pairs, &Tuple.to_list/1) ++ modules}
  end

  defp refs_constraint({:prefix, prefix}), do: prefix_constraint(prefix)

  defp refs_constraint({:caller, caller, path}),
    do: {["caller_id = #{@name_id} AND file_id = #{@file_id_of_path}"], [caller, path]}

  defp refs_constraint({:paths, paths}), do: paths_constraint(paths)

  # Subjects starting with `prefix` either have a module starting with it, or
  # have `prefix` up to one of its dots as their module and a name starting
  # with the rest.
  defp prefix_constraint(prefix) do
    splits =
      for {at, 1} <- :binary.matches(prefix, ".") do
        {binary_part(prefix, 0, at + 1), binary_part(prefix, at + 1, byte_size(prefix) - at - 1)}
      end

    {clauses, args} =
      [named_with("module_id", prefix)]
      |> Enum.concat(Enum.map(splits, fn {module, rest} -> in_module(module, rest) end))
      |> Enum.concat([in_module("", prefix)])
      |> Enum.unzip()

    {["(" <> Enum.map_join(clauses, " OR ", &"(#{&1})") <> ")"], Enum.concat(args)}
  end

  defp in_pairs(pairs) do
    """
    (module_id, name_id) IN (
      SELECT modules.id, names.id
      FROM (VALUES #{row_placeholders(pairs, 2)}) AS pairs
      JOIN names AS modules ON modules.text = pairs.column1
      JOIN names ON names.text = pairs.column2
    )
    """
  end

  defp paths_constraint(paths),
    do: {["file_id IN (SELECT id FROM files WHERE path IN (#{placeholders(paths)}))"], paths}

  defp in_module(module, name_prefix) do
    {clause, args} = named_with("name_id", name_prefix)
    {"module_id = #{@name_id} AND " <> clause, [module | args]}
  end

  defp named_with(column, prefix) do
    {clause, args} = starts_with("text", prefix)
    {"#{column} IN (SELECT id FROM names WHERE #{clause})", args}
  end

  defp starts_with(column, prefix) do
    case next_prefix(prefix) do
      {:ok, next} -> {"#{column} >= ? AND #{column} < ?", [prefix, next]}
      :overflow -> {"#{column} >= ?", [prefix]}
    end
  end

  defp selected?(selector, type) do
    matches_selector = selector_matcher(selector)
    fn %Entry{} = entry -> (type == :_ or entry.type == type) and matches_selector.(entry) end
  end

  defp selector_matcher(:all), do: fn _entry -> true end
  defp selector_matcher({:name, _name}), do: fn _entry -> true end
  defp selector_matcher({:paths, _paths}), do: fn _entry -> true end
  defp selector_matcher({:subject, key}), do: &(subject_key(&1.subject) == key)
  defp selector_matcher({:prefix, key}), do: &String.starts_with?(subject_key(&1.subject), key)
  defp selector_matcher({:caller, caller, _path}), do: &(&1.caller == caller)

  defp selector_matcher({:subjects, keys}) do
    keys = MapSet.new(keys)
    &MapSet.member?(keys, subject_key(&1.subject))
  end

  # Ids are only looked up for definitions, so `refs` has no index on them.
  def do_find_by_ids(%State{} = state, ids, type, subtype) when is_list(ids) do
    case ids do
      [] ->
        []

      [_ | _] when subtype not in [:_, :definition] ->
        []

      [_ | _] ->
        {clauses, args} = add_type_constraint(["defs.id IN (#{placeholders(ids)})"], ids, type)
        where = Enum.join(clauses, " AND ")

        with {:ok, rows} <-
               query(
                 state,
                 """
                 #{@entries_select}
                 #{where_clause(where)}
                 ORDER BY defs.entry_key
                 """,
                 args
               ) do
          entries_by_id =
            Enum.group_by(
              rows,
              fn [id | _rest] -> id end,
              &decode_entry/1
            )

          Enum.flat_map(ids, fn id -> Map.get(entries_by_id, id, []) end)
        end
    end
  end

  def do_find_by_paths(%State{}, [], _type, _subtype), do: []

  def do_find_by_paths(%State{} = state, paths, type, subtype) when is_list(paths) do
    result =
      paths
      |> Enum.uniq()
      |> Stream.chunk_every(query_chunk_size(type, subtype))
      |> Enum.reduce_while([], fn paths, batches ->
        case find_by_path_chunk(state, paths, type, subtype) do
          entries when is_list(entries) -> {:cont, [entries | batches]}
          {:error, _} = error -> {:halt, error}
        end
      end)

    case result do
      {:error, _} = error -> error
      batches -> batches |> Enum.reverse() |> List.flatten()
    end
  end

  def do_structure_for_path(%State{} = state, path) do
    case query(state, "SELECT structure FROM structures WHERE path = ? LIMIT 1", [path]) do
      {:ok, [[structure_blob]]} -> {:ok, decode_term(structure_blob)}
      {:ok, []} -> :error
      {:error, _} = error -> error
    end
  end

  def do_siblings(%State{} = state, %Entry{} = entry) do
    block_id = block_id_key(entry.block_id)

    with {:ok, rows} <-
           query(
             state,
             """
             #{@entries_select}
             WHERE defs.block_id = ? AND defs.file_id = #{@file_id_of_path}
             ORDER BY defs.id
             """,
             [block_id, entry.path]
           ),
         {:ok, references} <- block_references(state, entry, block_id) do
      rows
      |> Enum.map(&decode_entry/1)
      |> Enum.concat(references)
      |> Enum.sort_by(& &1.id)
      |> Enum.filter(&same_block_type?(entry, &1))
      |> Enum.uniq()
      |> then(&{:ok, &1})
    end
  end

  defp block_references(%State{}, %Entry{} = entry, _block_id) when Entry.is_block(entry),
    do: {:ok, []}

  defp block_references(%State{} = state, %Entry{} = entry, block_id) do
    case refs_result(
           state,
           query_refs(state, "WHERE refs.file_id = #{@file_id_of_path}", [entry.path])
         ) do
      references when is_list(references) ->
        {:ok, Enum.filter(references, &(block_id_key(&1.block_id) == block_id))}

      {:error, _} = error ->
        error
    end
  end

  def do_parent(%State{} = state, %Entry{} = entry) do
    with {:ok, structure} <- do_structure_for_path(state, entry.path),
         {:ok, child_path} <- child_path(structure, entry.block_id) do
      child_path = if Entry.is_block(entry), do: tl(child_path), else: child_path
      find_first_by_block_id(state, child_path)
    end
  end

  def do_parent(%State{}, :root), do: :error

  def do_destroy(%State{} = state) do
    with :ok <- close_database(state) do
      remove_database_root(state)
    end
  end

  defp reply(result, %State{} = state), do: {:reply, result, state}

  defp prepare_database(%State{} = state) do
    if state.conn do
      prepare_open_database(state)
    else
      open_database(state)
    end
  end

  defp open_database(%State{} = state) do
    with :ok <- ensure_database_directory(state),
         {:ok, conn} <- Exqlite.Basic.open(state.database_path) do
      state = %State{state | conn: conn}
      prepare_open_database(state)
    else
      {:error, _} = error ->
        {error, state}
    end
  end

  defp prepare_open_database(%State{} = state) do
    case initialize_schema(state) do
      {:ok, status} ->
        {{:ok, status}, state}

      {:error, reason} = error ->
        if recoverable_database_error?(reason) do
          reset_database_file(state)
        else
          {error, state}
        end
    end
  end

  defp initialize_schema(%State{} = state) do
    with :ok <- configure_database(state),
         :ok <- create_schema_table(state),
         {:ok, current_version} <- current_schema_version(state),
         {:ok, status} <- load_or_reset_schema(state, current_version),
         :ok <- exec(state, "PRAGMA optimize = 0x10002") do
      {:ok, status}
    end
  end

  defp configure_database(%State{} = state) do
    # SQLite can sort large indexes in parallel after the source workers finish.
    # Bound the extra sort workers to leave room for the connection's own thread.
    sort_workers = min(max(System.schedulers_online() - 1, 0), 4)

    with :ok <- exec(state, "PRAGMA busy_timeout = #{@busy_timeout_ms}"),
         :ok <- exec(state, "PRAGMA synchronous = NORMAL") do
      exec(state, "PRAGMA threads = #{sort_workers}")
    end
  end

  defp load_or_reset_schema(%State{} = state, @schema_version), do: load_status(state)
  defp load_or_reset_schema(%State{} = state, nil), do: reset_schema(state)
  defp load_or_reset_schema(%State{} = state, _version), do: reset_database_schema(state)

  defp create_schema_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS schema (
      id INTEGER PRIMARY KEY,
      version INTEGER NOT NULL,
      inserted_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    )
    """)
  end

  defp current_schema_version(%State{} = state) do
    case query(state, "SELECT MAX(version) FROM schema") do
      {:ok, [[version]]} -> {:ok, version}
      {:ok, []} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  defp reset_schema(%State{} = state) do
    with :ok <- exec(state, "DROP TABLE IF EXISTS defs"),
         :ok <- exec(state, "DROP TABLE IF EXISTS def_blobs"),
         :ok <- exec(state, "DROP TABLE IF EXISTS refs"),
         :ok <- exec(state, "DROP TABLE IF EXISTS files"),
         :ok <- exec(state, "DROP TABLE IF EXISTS types"),
         :ok <- exec(state, "DROP TABLE IF EXISTS names"),
         :ok <- exec(state, "DROP TABLE IF EXISTS structures"),
         :ok <- exec(state, "DROP TABLE IF EXISTS integrations"),
         :ok <- exec(state, "DROP TABLE IF EXISTS modules"),
         :ok <- create_defs_table(state),
         :ok <- create_refs_table(state),
         :ok <- create_files_table(state),
         :ok <- create_types_table(state),
         :ok <- create_names_table(state),
         :ok <- create_def_blobs_table(state),
         :ok <- create_structures_table(state),
         :ok <- create_integrations_table(state),
         :ok <- create_modules_table(state),
         :ok <- create_indexes(state),
         :ok <- exec(state, "INSERT INTO schema (version) VALUES (?)", [@schema_version]) do
      {:ok, :empty}
    end
  end

  defp reset_database_schema(%State{} = state) do
    with :ok <- exec(state, "DROP TABLE IF EXISTS schema"),
         :ok <- exec(state, "DROP TABLE IF EXISTS defs"),
         :ok <- exec(state, "DROP TABLE IF EXISTS def_blobs"),
         :ok <- exec(state, "DROP TABLE IF EXISTS refs"),
         :ok <- exec(state, "DROP TABLE IF EXISTS files"),
         :ok <- exec(state, "DROP TABLE IF EXISTS types"),
         :ok <- exec(state, "DROP TABLE IF EXISTS structures"),
         :ok <- exec(state, "DROP TABLE IF EXISTS integrations"),
         :ok <- exec(state, "DROP TABLE IF EXISTS modules"),
         # earlier schema versions kept every entry in these
         :ok <- exec(state, "DROP TABLE IF EXISTS entries"),
         :ok <- exec(state, "DROP TABLE IF EXISTS entry_blobs"),
         :ok <- create_schema_table(state) do
      reset_schema(state)
    end
  end

  defp load_status(%State{} = state) do
    with :ok <- create_defs_table(state),
         :ok <- create_refs_table(state),
         :ok <- create_files_table(state),
         :ok <- create_types_table(state),
         :ok <- create_names_table(state),
         :ok <- create_def_blobs_table(state),
         :ok <- create_structures_table(state),
         :ok <- create_integrations_table(state),
         :ok <- create_modules_table(state),
         :ok <- create_indexes(state),
         {:ok, result} <-
           query(state, "SELECT 1 FROM defs UNION ALL SELECT 1 FROM refs LIMIT 1") do
      case result do
        [] -> {:ok, :empty}
        [[1]] -> {:ok, :stale}
      end
    end
  end

  defp create_defs_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS defs (
      entry_key INTEGER PRIMARY KEY,
      id INTEGER NOT NULL,
      file_id INTEGER NOT NULL,
      module_id INTEGER NOT NULL,
      name_id INTEGER NOT NULL,
      caller TEXT,
      type_id INTEGER NOT NULL,
      block_id INTEGER NOT NULL
    )
    """)
  end

  defp create_refs_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS refs (
      ref_key INTEGER PRIMARY KEY,
      file_id INTEGER NOT NULL,
      module_id INTEGER NOT NULL,
      name_id INTEGER NOT NULL,
      type_id INTEGER NOT NULL,
      caller_id INTEGER,
      occurrences BLOB NOT NULL
    )
    """)
  end

  # NOTE(doorgan): module, function and caller names are normalized into a `names`
  # table to save on disk space. They tend to repeat a lot.
  defp create_names_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS names (
      id INTEGER PRIMARY KEY,
      text TEXT NOT NULL UNIQUE
    )
    """)
  end

  defp create_types_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS types (
      id INTEGER PRIMARY KEY,
      type BLOB NOT NULL UNIQUE
    )
    """)
  end

  # Each file's path is stored once, and entries refer to it by id: the path
  # would otherwise be repeated in every entry and in four of its indexes.
  # `max_id` holds the highest entry id stored for the file. Files without one
  # have nothing stored, and an update reindexes them.
  defp create_files_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS files (
      id INTEGER PRIMARY KEY,
      path TEXT NOT NULL UNIQUE,
      max_id INTEGER
    )
    """)
  end

  defp create_def_blobs_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS def_blobs (
      entry_key INTEGER PRIMARY KEY,
      entry BLOB NOT NULL
    )
    """)
  end

  defp create_structures_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS structures (
      path TEXT PRIMARY KEY,
      structure BLOB NOT NULL
    )
    """)
  end

  # Integration entries have no position and aren't definitions or references,
  # so they stay out of the queries on `defs` and `refs`.
  defp create_integrations_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS integrations (
      file_id INTEGER NOT NULL,
      subject TEXT NOT NULL,
      entry BLOB NOT NULL
    )
    """)
  end

  defp create_modules_table(%State{} = state) do
    exec(state, """
    CREATE TABLE IF NOT EXISTS modules (
      path TEXT PRIMARY KEY,
      module BLOB NOT NULL
    )
    """)
  end

  @indexes [
    "defs_definitions_idx ON defs (module_id, name_id, id, file_id, type_id)",
    "defs_caller_idx ON defs (caller, file_id, type_id) WHERE caller IS NOT NULL",
    "defs_id_idx ON defs (id, type_id)",
    "defs_file_block_idx ON defs (file_id, block_id, id)",
    "defs_type_idx ON defs (type_id)",
    "refs_subject_idx ON refs (module_id, name_id, type_id)",
    "refs_name_idx ON refs (name_id)",
    "refs_file_idx ON refs (file_id)",
    "integrations_subject_idx ON integrations (subject)",
    "integrations_file_idx ON integrations (file_id)"
  ]

  defp create_indexes(%State{} = state) do
    Enum.reduce_while(@indexes, :ok, fn index, :ok ->
      case exec(state, "CREATE INDEX IF NOT EXISTS " <> index) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp drop_indexes(%State{} = state) do
    Enum.reduce_while(@indexes, :ok, fn index, :ok ->
      [name | _] = String.split(index, " ", parts: 2)

      case exec(state, "DROP INDEX IF EXISTS " <> name) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @impl Backend
  def encode_batch(entries) do
    {integrations, entries} = Enum.split_with(entries, &(&1.subtype == :integration))
    blobs = shared_blobs(entries)
    {folded, entries} = fold_call_sites(entries)

    {definitions, order, groups, structures} =
      Enum.reduce(entries, {[], [], %{}, []}, fn
        %Entry{} = entry, {definitions, order, groups, structures}
        when Entry.is_structure(entry) ->
          {definitions, order, groups, [entry | structures]}

        %Entry{subtype: :reference} = entry, {definitions, order, groups, structures} ->
          group = {entry.subject, entry.caller, entry.type, entry.path}

          case groups do
            %{^group => references} ->
              {definitions, order, %{groups | group => [entry | references]}, structures}

            %{} ->
              {definitions, [group | order], Map.put(groups, group, [entry]), structures}
          end

        %Entry{subtype: :definition} = entry, {definitions, order, groups, structures} ->
          {[{entry, encode_row(entry)} | definitions], order, groups, structures}

        %Entry{subtype: subtype}, _acc ->
          raise ArgumentError,
                "entries can only be definitions or references, got #{inspect(subtype)}"
      end)

    definitions = Enum.reverse(definitions)

    refs =
      for group <- Enum.reverse(order),
          do: groups |> Map.fetch!(group) |> Enum.reverse() |> refs_args(folded, blobs)

    %{
      definitions: definitions,
      refs: refs,
      structures: Enum.reverse(structures),
      integrations: integrations,
      rows: length(definitions) + length(refs) + length(structures) + length(integrations),
      max_ids: max_ids(definitions, refs, integrations)
    }
  end

  # "Mod.Sub.fun/2" -> "Mod.Sub"
  defp call_module_key(subject) when is_binary(subject) do
    with [name | _] <- String.split(subject, "/", parts: 2),
         [_ | _] = dots <- :binary.matches(name, ".") do
      {at, _} = List.last(dots)
      binary_part(name, 0, at)
    else
      _ -> nil
    end
  end

  defp call_module_key(_subject), do: nil

  defp shared_blobs(entries) do
    Enum.reduce(entries, %{}, fn
      %Entry{subtype: :reference, type: type}, blobs ->
        Map.put_new_lazy(blobs, {:type, type}, fn -> blob(type) end)

      _entry, blobs ->
        blobs
    end)
  end

  # The module reference of a remote call starts where the call does and has
  # no caller of its own, so it is stored inside the call's occurrence.
  defp fold_call_sites(entries) do
    calls =
      for %Entry{subtype: :reference, type: {:function, :usage}, range: %Range{}} = call <-
            entries,
          into: %{},
          do: {call_site(call, call_module_key(subject_key(call.subject))), call.id}

    {modules, kept} = Enum.split_with(entries, &folded?(&1, calls))
    folded = Map.new(modules, &{Map.fetch!(calls, call_site(&1, subject_key(&1.subject))), &1})
    {folded, kept}
  end

  defp folded?(
         %Entry{subtype: :reference, type: :module, caller: nil, range: %Range{}} = module,
         calls
       ),
       do: is_map_key(calls, call_site(module, subject_key(module.subject)))

  defp folded?(%Entry{}, _calls), do: false

  defp call_site(%Entry{range: %Range{start: start_position}} = entry, module),
    do: {entry.path, module, start_position.line, start_position.character}

  defp refs_args([%Entry{} = first | _] = references, folded, blobs) do
    {module, name} = split_subject(subject_key(first.subject))

    max_id =
      references
      |> Enum.flat_map(fn %Entry{id: id} ->
        case folded do
          %{^id => %Entry{id: module_id}} -> [id, module_id]
          %{} -> [id]
        end
      end)
      |> Enum.max()

    [
      first.path,
      module,
      name,
      Map.fetch!(blobs, {:type, first.type}),
      max_id,
      first.caller,
      {:blob, pack_occurrences(references, folded)}
    ]
  end

  # We store each occurrence as its line and column, the column as the client
  # counts it too, so we can convert a reference for the client without reading
  # its document. A call's module reference starts where the call does, so
  # only its end is stored, and an end at the call's start means there is none.
  defp pack_occurrences(references, folded) do
    references
    |> Enum.map(fn %Entry{id: id, range: %Range{} = range} ->
      module_end =
        case folded do
          %{^id => %Entry{range: %Range{end: module_end}}} -> module_end
          %{} -> range.start
        end

      [encode_position(range.start), encode_position(range.end), encode_position(module_end)]
    end)
    |> IO.iodata_to_binary()
  end

  defp encode_position(%Position{} = position) do
    <<position.line::32, position.character::32, utf16_character(position)::32>>
  end

  defp utf16_character(%Position{} = position) do
    {:ok, %{character: character}} = Conversions.to_lsp(position)
    character
  end

  # "Mod.Sub.fun/2" -> {"Mod.Sub.", "fun/2"}, "fun/2" -> {"", "fun/2"}
  defp split_subject(subject) do
    case call_module_key(subject) do
      nil ->
        {"", subject}

      key ->
        module_size = byte_size(key) + 1

        {binary_part(subject, 0, module_size),
         binary_part(subject, module_size, byte_size(subject) - module_size)}
    end
  end

  defp insert_batches(%State{} = state, batches) do
    with :ok <- insert_entry_batches(state, Enum.flat_map(batches, & &1.definitions)),
         :ok <- insert_ref_batches(state, Enum.flat_map(batches, & &1.refs)),
         :ok <- insert_structures(state, Enum.flat_map(batches, & &1.structures)),
         :ok <- insert_integrations(state, Enum.flat_map(batches, & &1.integrations)) do
      update_max_ids(state, Enum.reduce(batches, %{}, &merge_max_ids(&2, &1.max_ids)))
    end
  end

  defp merge_max_ids(max_ids, batch_max_ids) do
    Map.merge(max_ids, batch_max_ids, fn _path, id, batch_id -> max(id, batch_id) end)
  end

  defp max_ids(definitions, refs, integrations) do
    max_ids =
      Enum.reduce(integrations, %{}, fn entry, max_ids ->
        Map.update(max_ids, entry.path, entry.id, &max(&1, entry.id))
      end)

    max_ids =
      Enum.reduce(definitions, max_ids, fn
        {_entry, {[id, path | _], _blob}}, max_ids when is_integer(id) ->
          Map.update(max_ids, path, id, &max(&1, id))

        _definition, max_ids ->
          max_ids
      end)

    Enum.reduce(refs, max_ids, fn [path, _, _, _, max_id, _, _], max_ids ->
      Map.update(max_ids, path, max_id, &max(&1, max_id))
    end)
  end

  defp update_max_ids(%State{}, max_ids) when map_size(max_ids) == 0, do: :ok

  # Entries of one file can come in several batches, so `max_id` keeps the
  # highest id written so far.
  defp update_max_ids(%State{} = state, max_ids) do
    max_ids
    |> Enum.chunk_every(div(@sqlite_variable_limit, 2))
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      sql = """
      INSERT INTO files (path, max_id) VALUES #{row_placeholders(batch, 2)}
      ON CONFLICT (path) DO UPDATE SET max_id = MAX(COALESCE(max_id, 0), excluded.max_id)
      """

      case exec(state, sql, Enum.flat_map(batch, fn {path, max_id} -> [path, max_id] end)) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_entry_batches(%State{}, []), do: :ok

  defp insert_entry_batches(%State{} = state, entries) do
    entries
    |> Stream.chunk_every(@insert_batch_size)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case insert_entry_batch(state, batch) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_entry_batch(%State{} = state, definitions) do
    rows = Enum.map(definitions, fn {_entry, row} -> row end)

    texts =
      Enum.flat_map(rows, fn {[_id, _path, module, name | _], _blob} -> [module, name] end)

    with {:ok, entry_key} <- next_entry_key(state),
         {:ok, file_ids} <- file_ids(state, Enum.map(rows, fn {[_id, path | _], _} -> path end)),
         {:ok, type_ids} <-
           type_ids(state, Enum.map(rows, fn {[_, _, _, _, _, type | _], _} -> type end)),
         {:ok, name_ids} <- name_ids(state, texts) do
      rows =
        rows
        |> Enum.map(fn {[id, path, module, name, caller, type, block_id], blob} ->
          {[
             id,
             Map.get(file_ids, path),
             Map.fetch!(name_ids, module),
             Map.fetch!(name_ids, name),
             caller,
             Map.get(type_ids, type),
             block_id
           ], blob}
        end)
        |> Enum.with_index(entry_key)

      with :ok <- insert_entry_rows(state, rows) do
        insert_def_blobs(state, rows)
      end
    end
  end

  defp insert_ref_batches(%State{}, []), do: :ok

  defp insert_ref_batches(%State{} = state, refs) do
    refs
    |> Stream.chunk_every(@insert_batch_size)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case insert_ref_batch(state, batch) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_ref_batch(%State{} = state, rows) do
    texts =
      for [_path, module, name, _type, _max_id, caller, _occurrences] <- rows,
          text <- [module, name, caller],
          is_binary(text),
          do: text

    with {:ok, file_ids} <- file_ids(state, Enum.map(rows, &hd/1)),
         {:ok, type_ids} <- type_ids(state, Enum.map(rows, &Enum.at(&1, 3))),
         {:ok, name_ids} <- name_ids(state, texts) do
      args =
        Enum.flat_map(rows, fn [path, module, name, type, _max_id, caller, occurrences] ->
          [
            Map.fetch!(file_ids, path),
            Map.fetch!(name_ids, module),
            Map.fetch!(name_ids, name),
            Map.fetch!(type_ids, type),
            caller && Map.fetch!(name_ids, caller),
            occurrences
          ]
        end)

      sql = """
      INSERT INTO refs (file_id, module_id, name_id, type_id, caller_id, occurrences)
      VALUES #{row_placeholders(rows, 6)}
      """

      exec(state, sql, args)
    end
  end

  defp name_ids(%State{names: names} = state, texts) do
    texts = Enum.uniq(texts)

    with :ok <- insert_names(state, Enum.reject(texts, &:ets.member(names, &1))) do
      {:ok, Map.new(texts, &{&1, :ets.lookup_element(names, &1, 2)})}
    end
  end

  defp insert_names(%State{}, []), do: :ok

  defp insert_names(%State{names: names} = state, texts) do
    with {:ok, inserted} <-
           query(
             state,
             "INSERT OR IGNORE INTO names (text) VALUES #{row_placeholders(texts, 1)} RETURNING text, id",
             texts
           ),
         {:ok, existing} <- existing_names(state, texts -- Enum.map(inserted, &hd/1)) do
      :ets.insert(names, Enum.map(inserted ++ existing, &List.to_tuple/1))
      :ok
    end
  end

  defp existing_names(%State{}, []), do: {:ok, []}

  defp existing_names(%State{} = state, texts) do
    query(state, "SELECT text, id FROM names WHERE text IN (#{placeholders(texts)})", texts)
  end

  defp encode_row(%Entry{} = entry) do
    {entry_args(entry), build_entry_blob(entry)}
  end

  defp next_entry_key(%State{} = state) do
    case query(state, "SELECT COALESCE(MAX(entry_key), 0) + 1 FROM defs") do
      {:ok, [[entry_key]]} -> {:ok, entry_key}
      {:error, _} = error -> error
    end
  end

  defp file_ids(%State{} = state, paths) do
    paths = Enum.uniq(paths)

    with :ok <-
           exec(
             state,
             "INSERT OR IGNORE INTO files (path) VALUES #{row_placeholders(paths, 1)}",
             paths
           ),
         {:ok, found} <-
           query(
             state,
             "SELECT path, id FROM files WHERE path IN (#{placeholders(paths)})",
             paths
           ) do
      {:ok, Map.new(found, fn [path, id] -> {path, id} end)}
    end
  end

  defp type_ids(%State{} = state, types) do
    types = Enum.uniq(types)

    with :ok <-
           exec(
             state,
             "INSERT OR IGNORE INTO types (type) VALUES #{row_placeholders(types, 1)}",
             types
           ),
         {:ok, found} <-
           query(
             state,
             "SELECT type, id FROM types WHERE type IN (#{placeholders(types)})",
             types
           ) do
      {:ok, Map.new(found, fn [type, id] -> {{:blob, type}, id} end)}
    end
  end

  defp insert_entry_rows(%State{} = state, rows) do
    sql = """
    INSERT INTO defs (entry_key, id, file_id, module_id, name_id, caller, type_id, block_id)
    VALUES #{row_placeholders(rows, 8)}
    """

    args =
      Enum.flat_map(rows, fn {{entry_args, _blob}, entry_key} -> [entry_key | entry_args] end)

    exec(state, sql, args)
  end

  defp insert_def_blobs(%State{} = state, rows) do
    sql = "INSERT INTO def_blobs (entry_key, entry) VALUES #{row_placeholders(rows, 2)}"
    args = Enum.flat_map(rows, fn {{_entry_args, blob}, entry_key} -> [entry_key, blob] end)

    exec(state, sql, args)
  end

  defp insert_structures(%State{}, []), do: :ok

  defp insert_structures(%State{} = state, structures) do
    structures
    |> Enum.chunk_every(@insert_batch_size)
    |> Enum.reduce_while(:ok, fn structures, :ok ->
      case insert_structure_batch(state, structures) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_structure_batch(%State{} = state, structures) do
    sql =
      "INSERT OR REPLACE INTO structures (path, structure) VALUES #{row_placeholders(structures, 2)}"

    args = Enum.flat_map(structures, fn entry -> [entry.path, blob(entry.subject)] end)

    exec(state, sql, args)
  end

  defp insert_integrations(%State{}, []), do: :ok

  defp insert_integrations(%State{} = state, integrations) do
    integrations
    |> Stream.chunk_every(@insert_batch_size)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case insert_integration_batch(state, batch) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_integration_batch(%State{} = state, integrations) do
    with {:ok, file_ids} <- file_ids(state, Enum.map(integrations, & &1.path)) do
      sql =
        "INSERT INTO integrations (file_id, subject, entry) VALUES #{row_placeholders(integrations, 3)}"

      args =
        Enum.flat_map(integrations, fn entry ->
          [Map.get(file_ids, entry.path), entry.subject, blob(entry)]
        end)

      exec(state, sql, args)
    end
  end

  defp insert_modules(%State{}, []), do: :ok

  defp insert_modules(%State{} = state, modules) do
    modules
    |> Enum.chunk_every(@insert_batch_size)
    |> Enum.reduce_while(:ok, fn modules, :ok ->
      sql = "INSERT INTO modules (path, module) VALUES #{row_placeholders(modules, 2)}"

      args =
        Enum.flat_map(modules, fn {path, module, application, exports} ->
          [path, blob({module, application, exports})]
        end)

      case exec(state, sql, args) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp entry_args(%Entry{} = entry) do
    subject = subject_key(entry.subject)

    # A function is named inside its module. Anything else, like a module, is
    # named by its whole subject.
    {module, name} =
      case entry.type do
        {kind, _} when kind in [:function, :macro] -> split_subject(subject)
        _type -> {"", subject}
      end

    [
      entry.id,
      entry.path,
      module,
      name,
      entry.caller,
      blob(entry.type),
      block_id_key(entry.block_id)
    ]
  end

  defp affected_paths(updated_entries, paths_to_clear) do
    updated_entries
    |> Enum.map(& &1.path)
    |> Kernel.++(paths_to_clear)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp delete_entries_for_paths(%State{}, [], _origin), do: {:ok, []}

  # Each path is a bound variable, so many paths are cleared a chunk at a time.
  defp delete_entries_for_paths(%State{} = state, paths, origin) do
    paths
    |> Enum.chunk_every(@sqlite_variable_limit)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, deleted_ids} ->
      case delete_entries_for_path_chunk(state, chunk, origin) do
        {:ok, chunk_ids} -> {:cont, {:ok, chunk_ids ++ deleted_ids}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp delete_entries_for_path_chunk(%State{} = state, paths, origin) do
    with {:ok, rows} <-
           query(
             state,
             "SELECT entry_key, id FROM defs WHERE file_id IN (#{file_ids_of_paths(paths)})",
             paths
           ),
         :ok <- delete_def_blobs_for_rows(state, rows),
         :ok <-
           exec(
             state,
             "DELETE FROM defs WHERE file_id IN (#{file_ids_of_paths(paths)})",
             paths
           ),
         :ok <-
           exec(state, "DELETE FROM refs WHERE file_id IN (#{file_ids_of_paths(paths)})", paths),
         :ok <- delete_beam_entries_for_path_chunk(state, paths, origin) do
      deleted_ids =
        rows
        |> Enum.map(fn [_entry_key, id] -> id end)
        |> Enum.reject(&is_nil/1)

      {:ok, deleted_ids}
    end
  end

  defp delete_beam_entries_for_path_chunk(%State{}, _paths, :source), do: :ok

  defp delete_beam_entries_for_path_chunk(%State{} = state, paths, :all) do
    with :ok <-
           exec(
             state,
             "DELETE FROM integrations WHERE file_id IN (#{file_ids_of_paths(paths)})",
             paths
           ),
         do: exec(state, "DELETE FROM files WHERE path IN (#{placeholders(paths)})", paths)
  end

  defp delete_def_blobs_for_rows(%State{}, []), do: :ok

  defp delete_def_blobs_for_rows(%State{} = state, rows) do
    rows
    |> Stream.chunk_every(@sqlite_variable_limit)
    |> Enum.reduce_while(:ok, fn rows, :ok ->
      entry_keys = Enum.map(rows, fn [entry_key, _id] -> entry_key end)

      case exec(
             state,
             "DELETE FROM def_blobs WHERE entry_key IN (#{placeholders(entry_keys)})",
             entry_keys
           ) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp delete_path_rows(%State{}, _table, []), do: :ok

  defp delete_path_rows(%State{} = state, table, paths) do
    paths
    |> Enum.chunk_every(@sqlite_variable_limit)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      case exec(state, "DELETE FROM #{table} WHERE path IN (#{placeholders(chunk)})", chunk) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp query_entries(%State{} = state, where, args) do
    query(state, @entries_select <> where, args)
  end

  defp query_refs(%State{} = state, where, args) do
    query(state, @refs_select <> where, args)
  end

  defp find_by_path_chunk(%State{} = state, paths, type, subtype) do
    find(state, {:paths, paths}, type, subtype)
  end

  defp query_chunk_size(type, subtype) do
    @sqlite_variable_limit - Enum.count([type, subtype], &(&1 != :_))
  end

  defp entries_result({:ok, rows}) do
    Enum.map(rows, &decode_entry/1)
  end

  defp entries_result({:error, _} = error), do: error

  defp refs_result(%State{}, {:ok, rows}), do: Enum.flat_map(rows, &decode_references/1)

  defp refs_result(%State{}, {:error, _} = error), do: error

  defp file_ids_of_paths(paths), do: "SELECT id FROM files WHERE path IN (#{placeholders(paths)})"

  defp where_clause(""), do: ""
  defp where_clause(where), do: "WHERE #{where}"

  defp placeholders(values), do: Enum.map_join(values, ", ", fn _ -> "?" end)

  defp row_placeholders(rows, columns) do
    row = "(" <> placeholders(1..columns) <> ")"
    Enum.map_join(rows, ", ", fn _ -> row end)
  end

  defp next_prefix(binary) when is_binary(binary) do
    binary
    |> :erlang.binary_to_list()
    |> Enum.reverse()
    |> increment_bytes()
  end

  defp increment_bytes([255 | rest]), do: increment_bytes(rest)

  defp increment_bytes([b | rest]) do
    {:ok, :erlang.list_to_binary(Enum.reverse([b + 1 | rest]))}
  end

  defp increment_bytes([]), do: :overflow

  defp add_type_constraint(clauses, args, :_), do: {clauses, args}

  defp add_type_constraint(clauses, args, value),
    do: {clauses ++ ["type_id = (SELECT id FROM types WHERE type = ?)"], args ++ [blob(value)]}

  defp transaction(%State{} = state, fun) do
    with :ok <- exec(state, "BEGIN IMMEDIATE") do
      result =
        case fun.() do
          :ok ->
            commit_transaction(state, :ok)

          {:ok, _} = result ->
            commit_transaction(state, result)

          {:ok, _, _} = result ->
            commit_transaction(state, result)

          {:error, _} = error ->
            exec(state, "ROLLBACK")
            error
        end

      # The rowids learned in this transaction are undone by its rollback or
      # deleted by a later replace, so none survive it.
      :ets.delete_all_objects(state.names)
      result
    end
  end

  defp commit_transaction(%State{} = state, result) do
    case exec(state, "COMMIT") do
      :ok ->
        result

      {:error, _} = error ->
        exec(state, "ROLLBACK")
        error
    end
  end

  defp sync_database(%State{conn: nil}), do: :ok
  defp sync_database(%State{}), do: :ok

  defp close_database(%State{conn: nil}), do: :ok
  defp close_database(%State{conn: conn}), do: Exqlite.Basic.close(conn)

  defp remove_database_root(%State{} = state) do
    case File.rm_rf(root_path(state.project, state.runtime_versions)) do
      {:ok, _paths} -> :ok
      {:error, reason, path} -> {:error, {reason, path}}
    end
  end

  defp reset_database_file(%State{} = state) do
    with :ok <- close_database(state),
         :ok <- remove_database_files(state),
         :ok <- ensure_database_directory(state),
         {:ok, conn} <- Exqlite.Basic.open(state.database_path) do
      state = %State{state | conn: conn}

      case initialize_schema(state) do
        {:ok, status} -> {{:ok, status}, state}
        {:error, _} = error -> {error, state}
      end
    else
      {:error, _} = error -> {error, %State{state | conn: nil}}
    end
  end

  defp remove_database_files(%State{} = state) do
    state.database_path
    |> database_files()
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case File.rm(path) do
        :ok -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {reason, path}}}
      end
    end)
  end

  defp database_files(database_path) do
    [database_path, database_path <> "-wal", database_path <> "-shm"]
  end

  defp ensure_database_directory(%State{} = state) do
    directory = Path.dirname(state.database_path)

    case File.mkdir_p(directory) do
      :ok -> :ok
      {:error, :eexist} -> if File.dir?(directory), do: :ok, else: {:error, {:eexist, directory}}
      {:error, reason} -> {:error, {reason, directory}}
    end
  end

  defp recoverable_database_error?(%{__struct__: Exqlite.Error, message: message}) do
    message in ["database disk image is malformed", "file is not a database"]
  end

  defp recoverable_database_error?(_reason), do: false

  defp exec(%State{} = state, statement, args \\ []) do
    timed(state, statement, args, fn ->
      case Exqlite.Basic.exec(state.conn, statement, args) do
        {:error, reason, _details} -> {:error, reason}
        result -> rows_to_ok(result)
      end
    end)
  end

  defp query(%State{} = state, statement, args \\ []) do
    timed(state, statement, args, fn ->
      case Exqlite.Basic.exec(state.conn, statement, args) do
        {:error, reason, _details} -> {:error, reason}
        result -> rows(result)
      end
    end)
  end

  defp timed(%State{} = state, statement, args, fun) do
    started_at = System.monotonic_time(:millisecond)
    result = fun.()
    elapsed_ms = System.monotonic_time(:millisecond) - started_at

    if elapsed_ms > @slow_query_threshold_ms do
      log_slow_query(state, statement, args, elapsed_ms)
    end

    result
  end

  defp log_slow_query(%State{} = state, statement, args, elapsed_ms) do
    query = String.trim(statement)

    case Exqlite.Basic.exec(state.conn, "EXPLAIN QUERY PLAN #{statement}", args) do
      {:error, _reason, _details} ->
        Logger.warning("[SQL SLOW] #{elapsed_ms}ms | #{query}")

      result ->
        case Exqlite.Basic.rows(result) do
          {:ok, [], _columns} ->
            Logger.warning("[SQL SLOW] #{elapsed_ms}ms | #{query}")

          {:ok, rows, _columns} ->
            plan =
              Enum.map_join(rows, "\n", fn row ->
                "  " <> Enum.map_join(row, " | ", &to_string/1)
              end)

            Logger.warning("[SQL SLOW] #{elapsed_ms}ms | #{query}\nEXPLAIN QUERY PLAN:\n#{plan}")

          {:error, _reason} ->
            Logger.warning("[SQL SLOW] #{elapsed_ms}ms | #{query}")
        end
    end
  end

  defp rows_to_ok(result) do
    case Exqlite.Basic.rows(result) do
      {:ok, _rows, _columns} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp rows(result) do
    case Exqlite.Basic.rows(result) do
      {:ok, rows, _columns} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  defp child_path(structure, child_id) do
    path =
      Enum.reduce_while(structure, [], fn
        {^child_id, _children}, children ->
          {:halt, [child_id | children]}

        {_, children}, path when map_size(children) == 0 ->
          {:cont, path}

        {current_id, children}, path ->
          case child_path(children, child_id) do
            {:ok, child_path} -> {:halt, [current_id | path] ++ Enum.reverse(child_path)}
            :error -> {:cont, path}
          end
      end)

    case path do
      [] -> :error
      path -> {:ok, Enum.reverse(path)}
    end
  end

  defp find_first_by_block_id(%State{} = state, block_ids) do
    Enum.reduce_while(block_ids, :error, fn block_id, failure ->
      case do_find_by_ids(state, [block_id], :_, :_) do
        [entry] -> {:halt, {:ok, entry}}
        {:error, _} = error -> {:halt, error}
        _ -> {:cont, failure}
      end
    end)
  end

  defp subject_key(:_), do: :_
  defp subject_key(subject) when is_binary(subject), do: subject
  defp subject_key(subject) when is_atom(subject), do: inspect(subject)
  defp subject_key(subject) when is_list(subject), do: List.to_string(subject)
  defp subject_key(subject), do: inspect(subject)

  defp block_id_key(:root), do: 0
  defp block_id_key(nil), do: 0
  defp block_id_key(block_id) when is_integer(block_id), do: block_id

  defp block_id(0), do: :root
  defp block_id(block_id) when is_integer(block_id), do: block_id

  # Every position carries its whole source line, and an entry's four
  # positions usually share one or two lines, so each line is stored once and
  # positions refer to it by index.
  defp build_entry_blob(%Entry{} = entry), do: entry |> entry_term() |> blob()

  defp entry_term(%Entry{} = entry) do
    subject_override = if !is_binary(entry.subject), do: entry.subject
    {lines, block_range} = compact_range(entry.block_range, [])
    {lines, range} = compact_range(entry.range, lines)

    {
      subject_override,
      entry.application,
      lines |> Enum.reverse() |> List.to_tuple(),
      block_range,
      range,
      entry.metadata
    }
  end

  defp decode_entry([id, path, subject_key, caller, type_blob, block_id, entry_blob]) do
    decode_entry(
      id,
      path,
      subject_key,
      caller,
      decode_term(type_blob),
      :definition,
      block_id,
      decode_term(entry_blob)
    )
  end

  defp decode_references([path, module, name, type_blob, caller, records]) do
    reference = %Entry{
      block_id: :root,
      path: path,
      subject: module <> name,
      caller: caller,
      subtype: :reference,
      type: decode_term(type_blob)
    }

    for <<start_position::binary-size(12), end_position::binary-size(12),
          module_end::binary-size(12) <- records>>,
        entry <-
          occurrence_entries(
            reference,
            module,
            decode_position(start_position),
            decode_position(end_position),
            decode_position(module_end)
          ),
        do: entry
  end

  defp occurrence_entries(%Entry{} = reference, module, start_position, end_position, module_end) do
    call = %Entry{reference | range: %Range{start: start_position, end: end_position}}

    if module_end == start_position do
      [call]
    else
      [
        call,
        %Entry{
          reference
          | subject: binary_part(module, 0, byte_size(module) - 1),
            caller: nil,
            type: :module,
            range: %Range{start: start_position, end: module_end}
        }
      ]
    end
  end

  defp decode_position(<<line::32, character::32, utf16_character::32>>),
    do: %Position{line: line, character: character, utf16_character: utf16_character}

  defp decode_entry(id, path, subject_key, caller, type, subtype, block_id, entry_term) do
    {subject_override, application, lines, block_range, range, metadata} = entry_term
    block_range = expand_range(block_range, lines)
    range = expand_range(range, lines)

    subject =
      case subject_override do
        nil -> subject_key
        subject -> subject
      end

    %Entry{
      application: application,
      id: id,
      block_id: block_id(block_id),
      block_range: block_range,
      path: path,
      range: range,
      subject: subject,
      caller: caller,
      subtype: subtype,
      type: type,
      metadata: metadata
    }
  end

  defp compact_range(nil, lines), do: {lines, nil}

  defp compact_range(%Range{start: start_position, end: end_position}, lines) do
    {lines, start_position} = compact_position(start_position, lines)
    {lines, end_position} = compact_position(end_position, lines)
    {lines, {start_position, end_position}}
  end

  # `lines` is in reverse order, so a line's index is counted from the end.
  defp compact_position(%Position{} = position, lines) do
    {lines, line_index} = line_index(lines, position.context_line)

    {lines,
     {
       position.line,
       position.character,
       position.valid?,
       line_index,
       position.document_line_count,
       position.starting_index
     }}
  end

  defp line_index(lines, line) do
    count = length(lines)

    case Enum.find_index(lines, &(&1 == line)) do
      nil -> {[line | lines], count}
      reversed_index -> {lines, count - 1 - reversed_index}
    end
  end

  defp expand_range(nil, _lines), do: nil

  defp expand_range({start_position, end_position}, lines) do
    %Range{
      start: expand_position(start_position, lines),
      end: expand_position(end_position, lines)
    }
  end

  defp expand_position(
         {line, character, valid?, line_index, document_line_count, starting_index},
         lines
       ) do
    %Position{
      line: line,
      character: character,
      valid?: valid?,
      context_line: elem(lines, line_index),
      document_line_count: document_line_count,
      starting_index: starting_index
    }
  end

  defp blob(term), do: {:blob, encode_term(term)}

  # Stored terms are a few hundred bytes at most, where setting up compression
  # costs far more than it saves.
  defp encode_term(term), do: :erlang.term_to_binary(term)
  defp decode_term(binary), do: :erlang.binary_to_term(binary)

  defp same_block_type?(left_entry, right_entry),
    do: Entry.is_block(left_entry) == Entry.is_block(right_entry)

  defp runtime_versions(%Project{} = project, opts) do
    Keyword.get_lazy(opts, :runtime_versions, fn ->
      {:ok, versions} = Expert.Project.MixProject.runtime_versions(project)
      versions
    end)
  end
end
