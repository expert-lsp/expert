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
  alias Expert.Search
  alias Forge.Ast
  alias Forge.Document
  alias Forge.Document.Changes
  alias Forge.Protocol.Convertible
  alias Forge.Result
  alias GenLSP.Structures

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
        :ok = Search.Indexer.update_open_documents(project)
        rename(project, analysis, params.position, params.new_name)

      _ ->
        {:error, :request_failed, "Document cannot be analyzed"}
    end
  end

  defp rename(project, analysis, position, new_name) do
    document_changes? = Configuration.client_supports_document_changes?()

    rename_files? =
      document_changes? and
        "rename" in List.wrap(Configuration.client_support(:resource_operations))

    case EngineApi.rename(project, analysis, position, new_name, rename_files?) do
      {:ok, []} ->
        {:ok, nil}

      {:ok, results} ->
        to_workspace_edit(results, document_changes?)

      {:error, :not_renamable} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, :request_failed, RenameError.message(reason)}
    end
  end

  defp to_workspace_edit(results, true) do
    with {:ok, document_changes} <- Result.map_ok(results, &to_document_changes/1) do
      {:ok, %Structures.WorkspaceEdit{document_changes: Enum.concat(document_changes)}}
    end
  end

  defp to_workspace_edit(results, false) do
    with {:ok, entries} <- Result.map_ok(results, &to_uri_edits/1) do
      {:ok, %Structures.WorkspaceEdit{changes: Map.new(entries)}}
    end
  end

  defp to_document_changes(%Changes{rename_file: rename_file} = changes) do
    with {:ok, text_document_edit} <- to_text_document_edit(changes) do
      {:ok, [text_document_edit | to_rename_file(rename_file)]}
    end
  end

  defp to_rename_file(nil), do: []

  defp to_rename_file(%Changes.RenameFile{} = rename_file) do
    [
      %Structures.RenameFile{
        kind: "rename",
        new_uri: rename_file.new_uri,
        old_uri: rename_file.old_uri,
        options: %Structures.RenameFileOptions{overwrite: false}
      }
    ]
  end

  defp to_text_document_edit(%Changes{document: document, version: version} = changes) do
    with {:ok, text_edits} <- Convertible.to_lsp(changes) do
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

  defp to_uri_edits(%Changes{document: document} = changes) do
    with {:ok, text_edits} <- Convertible.to_lsp(changes) do
      {:ok, {document.uri, text_edits}}
    end
  end
end
