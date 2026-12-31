defmodule Expert.Project.ReindexTest do
  use ExUnit.Case
  use Patch

  import Forge.EngineApi.Messages
  import Forge.Test.EventualAssertions
  import Forge.Test.Fixtures

  alias Expert.EngineApi
  alias Expert.Progress
  alias Expert.Project.EngineRuntime
  alias Expert.Project.Reindex
  alias Expert.Search.Indexer
  alias Expert.Search.Store
  alias Forge.Document
  alias Forge.Search.Indexer.Entry

  setup context do
    debounce_interval_millis = Map.get(context, :debounce_interval_millis, 0)
    project = project()
    patch(Progress, :begin, fn _title, _opts -> {:ok, System.unique_integer([:positive])} end)
    patch(Progress, :report, :ok)
    patch(Progress, :complete, :ok)

    case Map.get(context, :reindex_fun, :sleep) do
      :default ->
        start_reindex!(project, debounce_interval_millis: debounce_interval_millis)

      :none ->
        :ok

      :sleep ->
        start_reindex!(project,
          reindex_fun: fn _ -> Process.sleep(20) end,
          debounce_interval_millis: debounce_interval_millis
        )
    end

    {:ok, project: project}
  end

  test "it should allow reindexing", %{project: project} do
    assert :ok = Reindex.perform(project)
    assert Reindex.running?(project)
  end

  test "it fails if another index is running", %{project: project} do
    assert :ok = Reindex.perform(project)
    assert {:error, "Already Running"} = Reindex.perform(project)
  end

  test "it eventually becomes available", %{project: project} do
    assert :ok = Reindex.perform(project)
    refute_eventually(Reindex.running?(project))
  end

  test "another reindex can be enqueued", %{project: project} do
    assert :ok = Reindex.perform(project)
    assert_eventually(:ok = Reindex.perform(project))
  end

  def put_entries(uri, entries) do
    Process.put(uri, entries)
  end

  defp compiled(uri), do: file_compiled(document: Document.new(uri, "", 1))

  describe "file_compiled" do
    setup do
      test = self()

      patch(Indexer, :document, fn _project, %Document{uri: uri}, _calls ->
        entries =
          test
          |> Process.info()
          |> get_in([:dictionary])
          |> Enum.find_value(fn
            {^uri, value} -> value
            _ -> nil
          end)

        {:ok, Document.Path.ensure_path(uri), entries || []}
      end)

      patch(Store, :update, fn _project, uri, entries ->
        send(test, {:entries, uri, entries})
      end)

      start_supervised!(Expert.Application.document_store_child_spec())

      :ok
    end

    test "reindexes a compiled document", %{project: project} do
      uri = "file:///file.ex"
      path = Document.Path.ensure_path(uri)
      entries = [reference()]
      put_entries(uri, entries)
      :ok = Document.Store.open(uri, "", 1)
      send(Reindex.name(project), compiled(uri))
      assert_receive {:entries, ^path, ^entries}
    end

    test "skips a compiled document that is no longer open", %{project: project} do
      uri = "file:///file.ex"
      put_entries(uri, [reference()])
      send(Reindex.name(project), compiled(uri))
      refute_receive {:entries, _path, _entries}
    end

    test "skips a compiled document that cannot be parsed", %{project: project} do
      restore(Indexer)
      uri = Document.Path.ensure_uri(Path.join(Forge.Project.root_path(project), "lib/broken.ex"))
      :ok = Document.Store.open(uri, "defmodule Broken do", 1)

      send(
        Reindex.name(project),
        file_compiled(document: Document.new(uri, "defmodule Broken do", 1))
      )

      refute_receive {:entries, _path, _entries}
    end

    test "buffers updates if a reindex is in progress", %{project: project} do
      uri = "file:///file.ex"
      path = Document.Path.ensure_path(uri)
      new_entries = [reference(), definition()]
      put_entries(uri, new_entries)
      :ok = Document.Store.open(uri, "", 1)
      Reindex.perform(project)
      send(Reindex.name(project), compiled(uri))

      assert_receive {:entries, ^path, ^new_entries}
    end
  end

  describe "perform/1 with the default reindexer" do
    @tag reindex_fun: :default
    test "broadcasts success when refreshing the search index succeeds", %{project: project} do
      patch(Indexer, :create_index, fn ^project -> :ok end)
      patch(Indexer, :record_integrations, fn ^project -> :ok end)
      patch(EngineRuntime, :available?, fn ^project -> true end)

      test_pid = self()

      patch(EngineApi, :broadcast, fn ^project, message ->
        send(test_pid, {:broadcast, message})
        :ok
      end)

      assert :ok = Reindex.perform(project)

      assert_receive {:broadcast, project_reindex_requested(project: ^project)}
      assert_receive {:broadcast, project_reindexed(project: ^project, status: :success)}
      assert_called(Indexer.record_integrations(project))
    end

    @tag reindex_fun: :default
    test "broadcasts the error when refreshing the search index fails", %{project: project} do
      patch(Indexer, :create_index, fn ^project -> {:error, :refresh_failed} end)
      patch(Indexer, :record_integrations, fn ^project -> :ok end)
      patch(EngineRuntime, :available?, fn ^project -> true end)

      test_pid = self()

      patch(EngineApi, :broadcast, fn ^project, message ->
        send(test_pid, {:broadcast, message})
        :ok
      end)

      assert :ok = Reindex.perform(project)

      assert_receive {:broadcast, project_reindex_requested(project: ^project)}

      assert_receive {:broadcast,
                      project_reindexed(project: ^project, status: {:error, :refresh_failed})}

      refute_called(Indexer.record_integrations(project))
    end

    @tag reindex_fun: :default
    test "rebuilds the local index while the Engine is unavailable", %{project: project} do
      test_pid = self()
      patch(EngineRuntime, :available?, fn ^project -> false end)
      patch(Indexer, :warmup, fn ^project -> send(test_pid, :reindexed) end)

      assert :ok = Reindex.perform(project)
      assert_receive :reindexed
    end
  end

  defp start_reindex!(project, opts) do
    start_supervised!(%{
      id: Reindex,
      start: {Reindex, :start_link, [project, opts]}
    })
  end

  defp reference, do: %Entry{subtype: :reference}
  defp definition, do: %Entry{subtype: :definition}
end
