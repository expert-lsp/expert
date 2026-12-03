defmodule Expert.Provider.Handlers.Rename do
  @moduledoc """
  Handler for textDocument/rename requests.

  This handler executes the rename operation and returns the workspace edit
  containing all the text edits needed.
  """
  @behaviour Expert.Provider.Handler

  alias Expert.Configuration
  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Provider.RenameError
  alias Forge.Ast
  alias Forge.Document
  alias Forge.Document.Changes
  alias Forge.Protocol.Convertible
  alias GenLSP.Structures

  require Logger

  @impl Expert.Provider.Handler
  def handle(
        %GenLSP.Requests.TextDocumentRename{
          params: %Structures.RenameParams{} = params
        },
        %Context{} = context
      ) do
    %Context{document: document, project: project} = context

    case Document.Store.fetch(document.uri, :analysis) do
      {:ok, _document, %Ast.Analysis{valid?: true} = analysis} ->
        rename(project, analysis, params.position, params.new_name)

      _ ->
        {:error, :request_failed, "Document cannot be analyzed"}
    end
  end

  defp rename(project, analysis, position, new_name) do
    case EngineApi.rename(project, analysis, position, new_name) do
      {:ok, []} ->
        {:ok, nil}

      {:ok, results} ->
        to_workspace_edit(results, Configuration.client_supports_document_changes?())

      {:error, {:unsupported_entity, entity}} ->
        Logger.info("Cannot rename entity: #{inspect(entity)}")
        {:ok, nil}

      {:error, :nothing_to_rename} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, :request_failed, RenameError.message(reason)}
    end
  end

  defp to_workspace_edit(results, true) do
    with {:ok, document_changes} <- map_results(results, &to_text_document_edit/1) do
      {:ok, %Structures.WorkspaceEdit{document_changes: document_changes}}
    end
  end

  defp to_workspace_edit(results, false) do
    with {:ok, entries} <- map_results(results, &to_uri_edits/1) do
      {:ok, %Structures.WorkspaceEdit{changes: Map.new(entries)}}
    end
  end

  defp map_results(results, fun) do
    results
    |> Enum.reduce_while({:ok, []}, fn changes, {:ok, acc} ->
      case fun.(changes) do
        {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      error -> error
    end
  end

  defp to_text_document_edit(%Changes{document: document, edits: edits, version: version}) do
    with {:ok, text_edits} <- Convertible.to_lsp(edits) do
      text_document = %Structures.OptionalVersionedTextDocumentIdentifier{
        uri: document.uri,
        version: version
      }

      {:ok,
       %Structures.TextDocumentEdit{
         edits: text_edits,
         text_document: text_document
       }}
    end
  end

  defp to_uri_edits(%Changes{document: document, edits: edits}) do
    with {:ok, text_edits} <- Convertible.to_lsp(edits) do
      {:ok, {document.uri, text_edits}}
    end
  end
end
