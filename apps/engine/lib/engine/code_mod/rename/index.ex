defmodule Engine.CodeMod.Rename.Index do
  @moduledoc false
  alias Engine.ManagerApi
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @type error :: :index_not_ready | {:search_failed, term()}

  @spec ensure_loaded(Project.t()) :: :ok | {:error, :index_not_ready}
  def ensure_loaded(%Project{} = project) do
    if ManagerApi.search_store_loaded?(project) do
      :ok
    else
      {:error, :index_not_ready}
    end
  end

  @spec exact(Project.t(), String.t(), Entry.constraints()) ::
          {:ok, [Entry.t()]} | {:error, {:search_failed, term()}}
  def exact(%Project{} = project, subject, constraints) do
    project
    |> ManagerApi.search_store_exact(subject, constraints)
    |> to_result()
  end

  @spec exact_many(Project.t(), [String.t()], Entry.constraints()) ::
          {:ok, [Entry.t()]} | {:error, {:search_failed, term()}}
  def exact_many(%Project{} = project, subjects, constraints) do
    subjects
    |> Enum.reduce_while({:ok, []}, fn subject, {:ok, acc} ->
      case exact(project, subject, constraints) do
        {:ok, entries} -> {:cont, {:ok, [entries | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, entries |> Enum.reverse() |> Enum.concat()}
      {:error, _} = error -> error
    end
  end

  @spec prefix(Project.t(), String.t(), Entry.constraints()) ::
          {:ok, [Entry.t()]} | {:error, {:search_failed, term()}}
  def prefix(%Project{} = project, prefix, constraints) do
    project
    |> ManagerApi.search_store_prefix(prefix, constraints)
    |> to_result()
  end

  defp to_result({:ok, entries}) when is_list(entries), do: {:ok, entries}
  defp to_result({:error, reason}), do: {:error, {:search_failed, reason}}
  defp to_result([]), do: {:error, {:search_failed, :unavailable}}
end
