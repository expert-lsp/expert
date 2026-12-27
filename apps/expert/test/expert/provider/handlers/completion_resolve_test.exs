defmodule Expert.Provider.Handlers.CompletionResolveTest do
  use Expert.Test.Expert.CompletionCase

  alias Expert.Document.Context
  alias Expert.Protocol.Convert
  alias Expert.Provider.Handlers
  alias GenLSP.Requests.CompletionItemResolve
  alias GenLSP.Structures.CompletionItem
  alias GenLSP.Structures.MarkupContent

  defp resolve(item, project) do
    {:ok, request} = Convert.to_native(%CompletionItemResolve{id: 1, params: item})
    {:ok, item} = Handlers.CompletionResolve.handle(request, %Context{project: project})
    Convert.to_lsp(item)
  end

  test "adds the summary of a module", %{project: project} do
    {:ok, item} = project |> complete("GenSer|") |> fetch_completion(label: "GenServer")
    {:ok, item} = Convert.to_lsp(item)

    assert item.documentation == nil

    assert {:ok, %CompletionItem{documentation: %MarkupContent{value: summary}}} =
             resolve(item, project)

    assert summary =~ "A behaviour module"
  end

  test "adds the spec of a function", %{project: project} do
    {:ok, item} =
      project |> complete("Enum.ma|") |> fetch_completion(label: "map(enumerable, fun)")

    {:ok, item} = Convert.to_lsp(item)
    {:ok, resolved} = resolve(item, project)

    assert resolved.documentation.value =~ "Returns a list"
    assert resolved.documentation.value =~ "@spec map(t(), (element() -> any())) :: list()"
    assert resolved.text_edit == item.text_edit
  end

  test "does not add the documentation of a same-named function to a type", %{
    project: project
  } do
    source = ~q[
      defmodule Project.Shop do
        @type status :: atom
        @spec status() :: stat|
      ]

    {:ok, item} = project |> complete(source) |> fetch_completion(label: "status()")
    {:ok, item} = Convert.to_lsp(item)

    assert item.documentation == nil
    assert resolve(item, project) == {:ok, item}
  end

  test "returns the other items unchanged", %{project: project} do
    {:ok, item} = project |> complete("<<foo::ut|") |> fetch_completion(label: "utf8")
    {:ok, item} = Convert.to_lsp(item)
    request = %CompletionItemResolve{id: 1, params: item}

    # The item does not say to which document it belongs
    assert Handlers.CompletionResolve.handle(request, nil) == {:ok, item}
  end
end
