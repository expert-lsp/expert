defmodule Expert.Provider.Handlers.PrepareRenameTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.Fixtures

  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Provider.Handlers.PrepareRename
  alias Expert.Search
  alias Forge.Document
  alias GenLSP.Requests.TextDocumentPrepareRename
  alias GenLSP.Structures

  setup do
    start_supervised!(Expert.Application.document_store_child_spec())

    project = project()
    patch(Search.Indexer, :update_open_documents, :ok)
    uri = "file:///prepare_rename_handler.ex"
    :ok = Document.Store.open(uri, "defmodule A do\n  def run, do: :ok\nend\n", 1)
    {:ok, document} = Document.Store.fetch(uri)

    request = %TextDocumentPrepareRename{
      id: 1,
      params: %Structures.PrepareRenameParams{
        text_document: %Structures.TextDocumentIdentifier{uri: uri},
        position: %Structures.Position{line: 1, character: 7}
      }
    }

    {:ok, project: project, request: request, context: Context.new(uri, document, project)}
  end

  test "returns request_failed explaining why the function cannot be renamed", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :prepare_rename, fn ^project, _, _ ->
      {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, :impl}}
    end)

    assert {:error, :request_failed, message} = PrepareRename.handle(request, context)

    assert message ==
             "Cannot rename `init/1`: it implements a behaviour callback (@impl)"
  end

  test "returns request_failed suggesting to save and retry for a stale reference", %{
    project: project,
    request: request,
    context: context
  } do
    range =
      Document.Range.new(
        %Document.Position{line: 3, character: 5},
        %Document.Position{line: 3, character: 8}
      )

    patch(EngineApi, :prepare_rename, fn ^project, _, _ ->
      {:error, {:stale_reference, "/tmp/a.ex", range}}
    end)

    assert {:error, :request_failed, message} = PrepareRename.handle(request, context)
    assert message =~ "/tmp/a.ex:3"
    assert message =~ "Save all files"
  end

  test "returns nil when there is nothing to rename", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :prepare_rename, fn ^project, _, _ -> {:ok, nil} end)

    assert {:ok, nil} = PrepareRename.handle(request, context)
  end

  test "updates the index entries of open documents before preparing", %{
    project: project,
    request: request,
    context: context
  } do
    test = self()

    patch(Search.Indexer, :update_open_documents, fn ^project ->
      send(test, :open_documents_updated)
      :ok
    end)

    patch(EngineApi, :prepare_rename, fn ^project, _, _ ->
      assert_received :open_documents_updated
      {:ok, nil}
    end)

    assert {:ok, nil} = PrepareRename.handle(request, context)
  end

  test "returns the range and placeholder for a renamable function", %{
    project: project,
    request: request,
    context: context
  } do
    range =
      Document.Range.new(
        %Document.Position{line: 2, character: 7},
        %Document.Position{line: 2, character: 10}
      )

    patch(EngineApi, :prepare_rename, fn ^project, _, _ -> {:ok, "run", range} end)

    assert {:ok, %{placeholder: "run", range: %Structures.Range{}}} =
             PrepareRename.handle(request, context)
  end

  test "returns request_failed explaining that the project is still being indexed", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :prepare_rename, fn ^project, _, _ -> {:error, :index_not_ready} end)

    assert {:error, :request_failed, message} = PrepareRename.handle(request, context)
    assert message == "Cannot rename yet: the project is still being indexed."
  end

  test "returns request_failed explaining that the search index failed", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :prepare_rename, fn ^project, _, _ ->
      {:error, {:search_failed, :timeout}}
    end)

    assert {:error, :request_failed, message} = PrepareRename.handle(request, context)
    assert message =~ "search index"
    assert message =~ ":timeout"
  end

  test "returns a range and placeholder converted to LSP structures", %{
    project: project,
    request: request,
    context: context
  } do
    range =
      Document.Range.new(
        Document.Position.new(context.document, 2, 7),
        Document.Position.new(context.document, 2, 10)
      )

    patch(EngineApi, :prepare_rename, fn ^project, _, _ -> {:ok, "run", range} end)

    assert {:ok,
            %{
              placeholder: "run",
              range: %Structures.Range{
                start: %Structures.Position{line: 1, character: 6},
                end: %Structures.Position{line: 1, character: 9}
              }
            }} = PrepareRename.handle(request, context)
  end
end
