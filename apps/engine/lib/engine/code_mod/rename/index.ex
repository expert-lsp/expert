defmodule Engine.CodeMod.Rename.Index do
  @moduledoc false
  alias Engine.ManagerApi
  alias Forge.Document
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @type error :: :index_not_ready | {:search_failed, term()}

  @spec exact(Project.t(), String.t(), Entry.constraints()) ::
          {:ok, [Entry.t()]} | {:error, error()}
  def exact(%Project{} = project, subject, constraints) do
    project
    |> ManagerApi.search_store_exact(subject, constraints)
    |> to_result()
  end

  @spec exact_many(Project.t(), [String.t()], Entry.constraints()) ::
          {:ok, [Entry.t()]} | {:error, error()}
  def exact_many(%Project{} = project, subjects, constraints) do
    project
    |> ManagerApi.search_store_exact_many(subjects, constraints)
    |> to_result()
  end

  @spec prefix(Project.t(), String.t(), Entry.constraints()) ::
          {:ok, [Entry.t()]} | {:error, error()}
  def prefix(%Project{} = project, prefix, constraints) do
    project
    |> ManagerApi.search_store_prefix(prefix, constraints)
    |> to_result()
  end

  @spec function_entry?(Entry.t()) :: boolean()
  def function_entry?(entry), do: match?(%Entry{type: {:function, _}}, entry)

  defp to_result({:ok, entries}) when is_list(entries) do
    {:ok, Enum.filter(entries, &present?/1)}
  end

  defp to_result({:error, :loading}), do: {:error, :index_not_ready}
  defp to_result({:error, reason}), do: {:error, {:search_failed, reason}}
  defp to_result([]), do: {:error, {:search_failed, :unavailable}}

  # the index keeps the entries of deleted files until the next reindex
  defp present?(%Entry{path: path}) do
    uri = Document.Path.ensure_uri(path)
    File.exists?(path) or (Document.Store.open?(uri) and not Document.Store.temporary?(uri))
  end
end
