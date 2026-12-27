defmodule Expert.Provider.Handlers.CompletionResolve do
  @behaviour Expert.Provider.Handler

  alias Expert.CodeIntelligence.Completion.Translations
  alias Expert.Document.Context
  alias Expert.EngineApi
  alias GenLSP.Enumerations.MarkupKind
  alias GenLSP.Requests.CompletionItemResolve
  alias GenLSP.Structures.CompletionItem
  alias GenLSP.Structures.MarkupContent

  @impl Expert.Provider.Handler
  def handle(
        %CompletionItemResolve{params: %CompletionItem{data: %{"module" => _} = data} = item},
        %Context{project: project}
      ) do
    case documentation(data, project) do
      documentation when documentation in [nil, ""] ->
        {:ok, item}

      documentation ->
        markup = %MarkupContent{kind: MarkupKind.markdown(), value: documentation}
        {:ok, %CompletionItem{item | documentation: markup}}
    end
  end

  def handle(%CompletionItemResolve{params: item}, _context), do: {:ok, item}

  defp documentation(%{"module" => module, "function" => name, "arity" => arity}, project) do
    project
    |> EngineApi.function_summary(module, name, arity)
    |> Translations.Callable.documentation()
  end

  defp documentation(%{"module" => module}, project),
    do: EngineApi.module_summary(project, module)
end
