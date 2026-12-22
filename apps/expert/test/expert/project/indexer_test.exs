defmodule Expert.Project.IndexerTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.EngineApi.Messages
  import Forge.Test.EventualAssertions
  import Forge.Test.Fixtures

  alias Expert.Configuration
  alias Expert.EngineApi
  alias Expert.Integrations.Cache
  alias Expert.Project.EngineRuntime
  alias Expert.Project.Indexer
  alias Expert.Search
  alias Expert.Search.Store
  alias Expert.Search.Store.Backends.Sqlite

  setup do
    project = project()
    patch(Search.Indexer, :record_integrations, fn _project -> :ok end)
    Configuration.new() |> Configuration.set()
    Sqlite.destroy_all(project)

    start_supervised!(
      {Sqlite, [project, runtime_versions: %{erlang: "engine-erlang", elixir: "engine-elixir"}]}
    )

    start_supervised!({Store, [project, Sqlite]})
    start_supervised!({Search.Indexer.ModuleRegistry, project})
    start_supervised!({Cache, project})
    start_supervised!({Task.Supervisor, name: Indexer.task_supervisor_name(project)})
    patch(EngineApi, :call, fn _, _, _, _ -> flunk("Index tasks must not control the Engine") end)
    test_pid = self()
    patch(EngineApi, :broadcast, fn ^project, message -> send(test_pid, message) end)
    patch(EngineRuntime, :available?, fn _project -> true end)
    patch(Search.Indexer, :warmup, fn _ -> :ok end)

    on_exit(fn ->
      :persistent_term.erase(Configuration)
      Sqlite.destroy_all(project)
    end)

    {:ok, project: project}
  end

  test "creates an empty index on request", %{project: project} do
    test_pid = self()

    start_supervised!(
      {Indexer,
       [
         project,
         create_index: fn ^project ->
           send(test_pid, :create_index)
           :ok
         end,
         update_index: fn _, _ -> flunk("An empty index needs a full index") end
       ]}
    )

    send(Indexer.name(project), project_compiled(status: :success))

    assert_receive :create_index, 5_000
    assert_receive project_index_ready(project: ^project)
  end

  test "updates an existing index after a failed compile", %{project: project} do
    test_pid = self()
    patch(Store, :load_status, fn ^project -> :ready end)

    start_supervised!(
      {Indexer,
       [
         project,
         create_index: fn _ -> flunk("An existing index needs an update") end,
         update_index: fn ^project, opts ->
           send(test_pid, {:update_index, opts})
           :ok
         end
       ]}
    )

    send(Indexer.name(project), project_compiled(status: :error))

    assert_receive {:update_index, [compiled?: false]}, 5_000
    assert_receive project_index_ready(project: ^project)
  end

  test "the project is compiled once a compile finishes", %{project: project} do
    start_supervised!({Indexer, [project, create_index: fn _ -> :ok end]})
    refute Cache.compiled?(project)

    send(Indexer.name(project), project_compiled(status: :success))

    assert_receive project_index_ready(project: ^project), 5_000
    assert Cache.compiled?(project)
  end

  test "records the integrations after indexing a successful compile", %{project: project} do
    test_pid = self()

    patch(Search.Indexer, :record_integrations, fn ^project ->
      send(test_pid, :record_integrations)
      :ok
    end)

    start_supervised!({Indexer, [project, create_index: fn _ -> :ok end]})

    send(Indexer.name(project), project_compiled(status: :success))

    assert_receive :record_integrations, 5_000
    assert_receive project_index_ready(project: ^project)
  end

  test "leaves the integrations unrecorded after indexing a failed compile", %{project: project} do
    test_pid = self()

    patch(Search.Indexer, :record_integrations, fn ^project ->
      send(test_pid, :record_integrations)
      :ok
    end)

    start_supervised!({Indexer, [project, create_index: fn _ -> :ok end]})

    send(Indexer.name(project), project_compiled(status: :error))

    assert_receive project_index_ready(project: ^project), 5_000
    refute_received :record_integrations
  end

  test "records the integrations of a refresh that finishes behind a queued compile", %{
    project: project
  } do
    test_pid = self()

    patch(Search.Indexer, :record_integrations, fn ^project ->
      send(test_pid, :record_integrations)
      :ok
    end)

    start_supervised!(
      {Indexer,
       [
         project,
         create_index: fn _ ->
           send(test_pid, {:refresh, self()})

           receive do
             :finish -> :ok
           end
         end
       ]}
    )

    send(Indexer.name(project), project_compiled(status: :success))
    assert_receive {:refresh, first}, 5_000
    send(Indexer.name(project), project_compiled(status: :error))
    :sys.get_state(Indexer.name(project))
    send(first, :finish)

    assert_receive :record_integrations, 5_000
    assert_receive {:refresh, second}
    send(second, :finish)
    assert_receive project_index_ready(project: ^project)
    refute_received :record_integrations
  end

  test "rebuilds after an incremental Store write fails", %{project: project} do
    test_pid = self()
    patch(Store, :load_status, fn ^project -> :ready end)

    start_supervised!(
      {Indexer,
       [
         project,
         create_index: fn ^project ->
           send(test_pid, :create_index)
           :ok
         end,
         update_index: fn ^project, opts ->
           send(test_pid, {:update_index, opts})
           {:error, {:store, :write_failed}}
         end
       ]}
    )

    send(Indexer.name(project), project_compiled(status: :success))

    assert_receive {:update_index, [compiled?: true]}, 5_000
    assert_receive :create_index
    assert_receive project_index_ready(project: ^project)
  end

  test "a refresh cancels unfinished warmup and keeps the project registry", %{project: project} do
    test_pid = self()

    patch(Search.Indexer, :warmup, fn ^project ->
      registry = Search.Indexer.ModuleRegistry.name(project)
      send(test_pid, {:warmup, self(), registry})
      Process.sleep(:infinity)
    end)

    start_supervised!(
      {Indexer,
       [
         project,
         create_index: fn ^project ->
           send(test_pid, :create_index)
           :ok
         end
       ]}
    )

    assert_receive {:warmup, pid, registry}, 5_000
    ref = Process.monitor(pid)
    send(Indexer.name(project), project_compiled(status: :success))

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert_receive :create_index
    assert :ets.info(registry, :owner) == Process.whereis(registry)
    assert_receive project_index_ready(project: ^project)
  end

  test "a local refresh creates an empty index from source and BEAM files", %{project: project} do
    test_pid = self()
    calls = :atomics.new(1, [])

    patch(EngineRuntime, :available?, fn _project -> false end)

    patch(Search.Indexer, :warmup, fn ^project ->
      case :atomics.add_get(calls, 1, 1) do
        1 ->
          send(test_pid, :warmup)
          Process.sleep(:infinity)

        2 ->
          send(test_pid, :local_refresh)
          :ok
      end
    end)

    start_supervised!({Indexer, project})
    assert_receive :warmup
    Indexer.refresh(project)

    assert_receive :local_refresh, 5_000
  end

  test "completed warmup permits a later refresh", %{project: project} do
    test_pid = self()

    patch(Search.Indexer, :warmup, fn ^project ->
      send(test_pid, {:warmup, self()})
      :ok
    end)

    start_supervised!({Indexer, [project, create_index: fn _ -> :ok end]})
    assert_receive {:warmup, pid}, 5_000
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    refute_receive project_index_ready()

    send(Indexer.name(project), project_compiled(status: :success))
    assert_receive project_index_ready(project: ^project)
  end

  test "failed warmup permits a later refresh", %{project: project} do
    test_pid = self()

    patch(Search.Indexer, :warmup, fn _ ->
      send(test_pid, {:warmup, self()})
      exit(:warmup_failed)
    end)

    start_supervised!({Indexer, [project, create_index: fn _ -> :ok end]})
    assert_receive {:warmup, pid}, 5_000
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    send(Indexer.name(project), project_compiled(status: :success))
    assert_receive project_index_ready(project: ^project)
  end

  test "skips warmup when the store has a persisted index", %{project: project} do
    patch(EngineRuntime, :available?, fn _project -> false end)
    patch(Store, :load_status, :stale)
    patch(Search.Indexer, :warmup, fn _ -> flunk("A persisted index does not need warmup") end)
    start_supervised!({Indexer, project})
    assert_eventually(is_nil(:sys.get_state(Indexer.name(project)).task))
  end

  test "updates a persisted index from disk while the Engine is unavailable", %{
    project: project
  } do
    test_pid = self()

    {:ok, _config} = Configuration.on_change(%{"enableCompilation" => false})
    patch(EngineRuntime, :available?, fn _project -> false end)
    patch(Store, :load_status, :stale)

    patch(Search.Indexer, :update_from_disk, fn ^project ->
      send(test_pid, :update_from_disk)
      :ok
    end)

    start_supervised!({Indexer, project})

    assert_receive :update_from_disk, 5_000
    refute_receive project_index_ready()
  end

  test "records the integrations after a refresh without the Engine", %{project: project} do
    test_pid = self()

    patch(EngineRuntime, :available?, fn _project -> false end)
    patch(Store, :load_status, :stale)
    patch(Search.Indexer, :update_from_disk, fn ^project -> :ok end)

    patch(Search.Indexer, :record_integrations, fn ^project, false ->
      send(test_pid, :record_integrations)
      :ok
    end)

    start_supervised!({Indexer, project})
    Indexer.refresh(project)

    assert_receive :record_integrations, 5_000
    refute_receive project_index_ready()
  end

  test "a refresh without the Engine forgets the previous compile", %{project: project} do
    test_pid = self()
    patch(Store, :load_status, :ready)
    patch(Search.Indexer, :update_from_disk, fn ^project -> :ok end)

    start_supervised!(
      {Indexer,
       [
         project,
         update_index: fn ^project, opts ->
           send(test_pid, {:update_index, opts})
           :ok
         end
       ]}
    )

    send(Indexer.name(project), project_compiled(status: :success))
    assert_receive {:update_index, [compiled?: true]}, 5_000
    assert_receive project_index_ready(project: ^project)

    patch(EngineRuntime, :available?, fn _project -> false end)
    Indexer.refresh(project)
    assert_eventually(is_nil(:sys.get_state(Indexer.name(project)).task))

    patch(EngineRuntime, :available?, fn _project -> true end)
    Indexer.refresh(project)
    assert_receive {:update_index, [compiled?: false]}, 5_000
  end

  test "coalesces refresh requests and reports readiness after the final refresh", %{
    project: project
  } do
    test_pid = self()

    start_supervised!(
      {Indexer,
       [
         project,
         create_index: fn _ ->
           send(test_pid, {:refresh, self()})

           receive do
             :finish -> :ok
           end
         end
       ]}
    )

    send(Indexer.name(project), project_compiled(status: :success))
    assert_receive {:refresh, first}, 5_000
    send(Indexer.name(project), project_compiled(status: :success))
    send(Indexer.name(project), project_compiled(status: :success))
    :sys.get_state(Indexer.name(project))
    send(first, :finish)

    assert_receive {:refresh, second}
    refute_receive project_index_ready()
    send(second, :finish)
    assert_receive project_index_ready(project: ^project)
    refute_receive {:refresh, _}
  end
end
