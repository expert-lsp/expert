defmodule Expert.Integrations.SemanticMetadata.Source do
  @moduledoc false

  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata.CursorScope
  alias Expert.Integrations.SemanticMetadata.Indexer
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Search.Store
  alias Forge.Ast
  alias Forge.Document
  alias Forge.Project

  @integration_entries [type: :metadata, subtype: :integration]

  def environments(project, path) do
    case Store.exact(project, Indexer.environment_subject(path), @integration_entries) do
      {:ok, entries} -> entries |> Enum.map(& &1.metadata.payload) |> Enum.uniq() |> Enum.sort()
      _ -> []
    end
  end

  def files(project, document) do
    languages = for %{language_id: id} <- document.contexts, do: id
    sigils = for %{sigil: name} <- document.contexts, do: name
    environments = if languages == [], do: %{}, else: environments(project)
    root = Project.root_path(project)

    # Open documents may hold text the index has not seen yet.
    open =
      for file <- Document.Store.open_documents(),
          Forge.Path.parent_path?(file.path, root),
          into: %{},
          do: {Forge.Path.normalize(file.path), file}

    closed =
      for path <-
            Enum.uniq(Map.keys(environments) ++ Enum.flat_map(sigils, &sigil_paths(project, &1))),
          not Map.has_key?(open, path),
          {:ok, text} <- [Expert.File.read(path)],
          String.valid?(text),
          do: Document.new(path, text, 0)

    for file <- Map.values(open) ++ closed,
        found = sigils(project, file, sigils),
        file.language_id in languages or found != [] do
      %{
        path: file.path,
        language_id: file.language_id,
        source: Document.to_string(file),
        sigils: found,
        environments: Map.get(environments, Forge.Path.normalize(file.path), [])
      }
    end
  end

  defp environments(project) do
    prefix = Indexer.environment_subject_prefix()

    case Store.prefix(project, prefix, @integration_entries) do
      {:ok, entries} ->
        entries
        |> Enum.group_by(&String.replace_prefix(&1.subject, prefix, ""), & &1.metadata.payload)
        |> Map.new(fn {path, environments} ->
          {path, environments |> Enum.uniq() |> Enum.sort()}
        end)

      _ ->
        %{}
    end
  end

  defp sigil_paths(project, sigil) do
    case Store.exact(project, {:name, "sigil_#{sigil}/2"}, subtype: :reference) do
      {:ok, entries} -> Enum.map(entries, &Forge.Path.normalize(&1.path))
      _ -> []
    end
  end

  defp sigils(project, %{language_id: id} = file, [_ | _] = names)
       when id in ["elixir", "elixir-script"] do
    for sigil <- CursorScope.sigils(Ast.analyze(file), names) do
      at = Positions.to_range(file, sigil.range).start

      Map.put(
        sigil,
        :environment,
        EngineApi.cursor_env(project, file, at) || %{module: nil, aliases: %{}, imports: []}
      )
    end
  end

  defp sigils(_project, _file, _names), do: []
end
