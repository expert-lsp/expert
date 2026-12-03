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
end
