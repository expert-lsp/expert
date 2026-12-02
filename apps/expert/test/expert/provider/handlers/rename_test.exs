defmodule Expert.Provider.Handlers.RenameTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.Fixtures

  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Provider.Handlers.Rename
  alias Forge.Document
  alias GenLSP.Requests.TextDocumentRename
  alias GenLSP.Structures

  setup do
    start_supervised!(Expert.Application.document_store_child_spec())
    Expert.Configuration.new() |> Expert.Configuration.set()
    on_exit(fn -> :persistent_term.erase(Expert.Configuration) end)

    project = project()
    uri = "file:///rename_handler.ex"
    :ok = Document.Store.open(uri, "defmodule A do\n  def run, do: :ok\nend\n", 1)
    {:ok, document} = Document.Store.fetch(uri)

    request = %TextDocumentRename{
      id: 1,
      params: %Structures.RenameParams{
        text_document: %Structures.TextDocumentIdentifier{uri: uri},
        position: %Structures.Position{line: 1, character: 7},
        new_name: "execute"
      }
    }

    {:ok, project: project, request: request, context: Context.new(uri, document, project)}
  end

  test "returns request_failed with a readable message for an invalid name", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ -> {:error, {:invalid_name, "Foo"}} end)

    assert {:error, :request_failed, message} = Rename.handle(request, context)
    assert message =~ ~s("Foo" is not a valid function name)
  end

  test "returns request_failed suggesting to save and retry for a stale reference", %{
    project: project,
    request: request,
    context: context
  } do
    range =
      Document.Range.new(%Document.Position{line: 3, character: 5}, %Document.Position{
        line: 3,
        character: 8
      })

    patch(EngineApi, :rename, fn ^project, _, _, _, _ ->
      {:error, {:stale_reference, "/tmp/a.ex", range}}
    end)

    assert {:error, :request_failed, message} = Rename.handle(request, context)
    assert message =~ "/tmp/a.ex:3"
    assert message =~ "Save all files"
  end

  test "returns nil when there is nothing to rename", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ -> {:ok, []} end)

    assert {:ok, nil} = Rename.handle(request, context)
  end
end
