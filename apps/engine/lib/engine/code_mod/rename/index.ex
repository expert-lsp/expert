defmodule Engine.CodeMod.Rename.Index do
  @moduledoc false
  alias Engine.ManagerApi
  alias Forge.Search.Indexer.Entry

  @spec exact(String.t(), Entry.constraints()) :: [Entry.t()]
  def exact(subject, constraints) do
    case ManagerApi.search_store_exact(Engine.get_project(), subject, constraints) do
      {:ok, entries} -> entries
      _ -> []
    end
  end

  @spec prefix(String.t(), Entry.constraints()) :: [Entry.t()]
  def prefix(prefix, constraints) do
    case ManagerApi.search_store_prefix(Engine.get_project(), prefix, constraints) do
      {:ok, entries} -> entries
      _ -> []
    end
  end
end
