defmodule Expert.Integrations.Extensions.Indexer do
  @behaviour Expert.Integrations

  alias Expert.Search.Store
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @provider "extension"

  @impl Expert.Integrations
  def index(_project, _beam, _exports, metadata, source_path) do
    for {"expert_extension", {"expert_extension_v1", %{"facets" => %{} = facets}}} <-
          Map.get(metadata, "attributes", []),
        Enum.all?(Map.values(facets), &is_list/1),
        do: Entry.integration(source_path, @provider, :handlers, metadata["module"], facets)
  end

  @doc "Returns the handlers of each facet, grouped by the application that defines them."
  def facets_by_app(%Project{} = project) do
    prefix = Entry.integration_subject_prefix(@provider, :handlers)

    case Store.prefix(project, prefix, type: :metadata, subtype: :integration) do
      {:ok, entries} ->
        entries
        |> Enum.sort_by(& &1.subject)
        |> Enum.group_by(&Atom.to_string(&1.application), & &1.metadata.payload)
        |> Map.new(fn {app, facets} -> {app, Enum.reduce(facets, &merge/2)} end)

      _ ->
        %{}
    end
  end

  defp merge(facets, merged) do
    Map.merge(merged, facets, fn _facet, left, right -> left ++ right end)
  end
end
