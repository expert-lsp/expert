defmodule Expert.Provider.Handlers.RenameTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.Fixtures

  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Provider.Handlers.Rename
  alias Expert.Search
  alias Forge.Document
  alias Forge.Document.Changes
  alias GenLSP.Requests.TextDocumentRename
  alias GenLSP.Structures
  alias GenLSP.Structures.ClientCapabilities
  alias GenLSP.Structures.WorkspaceClientCapabilities
  alias GenLSP.Structures.WorkspaceEditClientCapabilities

  setup do
    start_supervised!(Expert.Application.document_store_child_spec())
    Expert.Configuration.new() |> Expert.Configuration.set()
    on_exit(fn -> :persistent_term.erase(Expert.Configuration) end)

    project = project()
    patch(Search.Indexer, :update_open_documents, :ok)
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

  test "updates the index entries of open documents before renaming", %{
    project: project,
    request: request,
    context: context
  } do
    test = self()

    patch(Search.Indexer, :update_open_documents, fn ^project ->
      send(test, :open_documents_updated)
      :ok
    end)

    patch(EngineApi, :rename, fn ^project, _, _, _, _ ->
      assert_received :open_documents_updated
      {:ok, []}
    end)

    assert {:ok, nil} = Rename.handle(request, context)
  end

  test "returns nil when the cursor is not on an entity", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ -> {:error, :not_renamable} end)

    assert {:ok, nil} = Rename.handle(request, context)
  end

  test "returns request_failed explaining a conflict with an existing definition", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ ->
      {:error, {:name_conflict, {MyApp.Users, :existing, 1}, :already_defined}}
    end)

    assert {:error, :request_failed, message} = Rename.handle(request, context)
    assert message == "Cannot rename to `existing/1`: MyApp.Users already defines `existing/1`"
  end

  test "returns request_failed explaining a conflict with an imported function", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ ->
      {:error, {:name_conflict, {MyApp.Users, :length, 1}, {:imported, Kernel}}}
    end)

    assert {:error, :request_failed, message} = Rename.handle(request, context)

    assert message ==
             "Cannot rename to `length/1`: conflicts with Kernel.length/1 imported into MyApp.Users"
  end

  for {reason, expected} <- [
        {:impl, "it implements a behaviour callback (@impl)"},
        {:defimpl, "it is defined inside a protocol implementation (defimpl)"},
        {{:behaviour, GenServer}, "it implements a callback of the GenServer behaviour"},
        {:overridable, "it is marked as overridable (defoverridable)"},
        {:quoted, "it is defined inside a quote block and generated into other modules"},
        {:use_injected, "it is injected into MyApp.Server by `use`"}
      ] do
    test "returns request_failed explaining unsupported rename for #{inspect(reason)}", %{
      project: project,
      request: request,
      context: context
    } do
      patch(EngineApi, :rename, fn ^project, _, _, _, _ ->
        {:error, {:unsupported_rename, {MyApp.Server, :init, 1}, unquote(Macro.escape(reason))}}
      end)

      assert {:error, :request_failed, message} = Rename.handle(request, context)
      assert message == "Cannot rename `init/1`: " <> unquote(expected)
    end
  end

  test "returns request_failed explaining that the project is still being indexed", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ -> {:error, :index_not_ready} end)

    assert {:error, :request_failed, message} = Rename.handle(request, context)
    assert message == "Cannot rename yet: the project is still being indexed."
  end

  test "returns request_failed explaining that the search index failed", %{
    project: project,
    request: request,
    context: context
  } do
    patch(EngineApi, :rename, fn ^project, _, _, _, _ -> {:error, {:search_failed, :timeout}} end)

    assert {:error, :request_failed, message} = Rename.handle(request, context)
    assert message =~ "search index"
    assert message =~ ":timeout"
  end

  describe "workspace edit shape" do
    setup %{project: project} do
      opened_uri = "file:///rename_handler.ex"
      unopened_uri = "file:///rename_handler_unopened.ex"

      {:ok, opened} = Document.Store.fetch(opened_uri)
      unopened = Document.new(unopened_uri, "def run, do: :ok\n", 0)

      results = [
        Changes.new(opened, [edit(opened, "execute")]),
        Changes.new(unopened, [edit(unopened, "execute")], nil)
      ]

      patch(EngineApi, :rename, fn ^project, _, _, _, _ -> {:ok, results} end)

      {:ok, opened_uri: opened_uri, unopened_uri: unopened_uri}
    end

    test "returns document changes when the client supports them", %{
      request: request,
      context: context,
      opened_uri: opened_uri,
      unopened_uri: unopened_uri
    } do
      put_client_document_changes(true)

      assert {:ok, %Structures.WorkspaceEdit{changes: nil, document_changes: document_changes}} =
               Rename.handle(request, context)

      assert [
               %Structures.TextDocumentEdit{
                 text_document: %Structures.OptionalVersionedTextDocumentIdentifier{
                   uri: ^opened_uri,
                   version: 1
                 },
                 edits: [%Structures.TextEdit{new_text: "execute"}]
               },
               %Structures.TextDocumentEdit{
                 text_document: %Structures.OptionalVersionedTextDocumentIdentifier{
                   uri: ^unopened_uri,
                   version: nil
                 },
                 edits: [%Structures.TextEdit{new_text: "execute"}]
               }
             ] = document_changes
    end

    test "returns a changes map when the client does not support document changes", %{
      request: request,
      context: context,
      opened_uri: opened_uri,
      unopened_uri: unopened_uri
    } do
      put_client_document_changes(false)

      assert {:ok, %Structures.WorkspaceEdit{document_changes: nil, changes: changes}} =
               Rename.handle(request, context)

      assert changes |> Map.keys() |> Enum.sort() == Enum.sort([opened_uri, unopened_uri])
      assert [%Structures.TextEdit{new_text: "execute"}] = changes[opened_uri]
      assert [%Structures.TextEdit{new_text: "execute"}] = changes[unopened_uri]
    end

    test "returns a file rename after the edits of its document", %{
      project: project,
      request: request,
      context: context,
      opened_uri: opened_uri
    } do
      new_uri = "file:///rename_handler_renamed.ex"
      {:ok, opened} = Document.Store.fetch(opened_uri)

      changes = %Changes{
        Changes.new(opened, [edit(opened, "Renamed")])
        | rename_file: Changes.RenameFile.new(opened_uri, new_uri)
      }

      patch(EngineApi, :rename, fn ^project, _, _, _, true -> {:ok, [changes]} end)
      put_client_document_changes(true, ["rename"])

      assert {:ok, %Structures.WorkspaceEdit{document_changes: document_changes}} =
               Rename.handle(request, context)

      assert [
               %Structures.TextDocumentEdit{
                 text_document: %Structures.OptionalVersionedTextDocumentIdentifier{
                   uri: ^opened_uri
                 }
               },
               %Structures.RenameFile{
                 kind: "rename",
                 old_uri: ^opened_uri,
                 new_uri: ^new_uri,
                 options: %Structures.RenameFileOptions{overwrite: false}
               }
             ] = document_changes
    end

    test "does not ask for file renames when the client cannot rename files", %{
      project: project,
      request: request,
      context: context
    } do
      patch(EngineApi, :rename, fn ^project, _, _, _, false -> {:ok, []} end)
      put_client_document_changes(true, ["create"])

      assert {:ok, nil} = Rename.handle(request, context)
    end

    test "returns a changes map when the client declares no workspace edit capabilities", %{
      request: request,
      context: context
    } do
      assert {:ok, %Structures.WorkspaceEdit{document_changes: nil, changes: %{}}} =
               Rename.handle(request, context)
    end
  end

  defp edit(document, text) do
    start = Document.Position.new(document, 1, 1)
    Document.Edit.new(text, Document.Range.new(start, start))
  end

  defp put_client_document_changes(value, resource_operations \\ nil) do
    %ClientCapabilities{
      workspace: %WorkspaceClientCapabilities{
        workspace_edit: %WorkspaceEditClientCapabilities{
          document_changes: value,
          resource_operations: resource_operations
        }
      }
    }
    |> Expert.Configuration.new("test")
    |> Expert.Configuration.set()
  end
end
