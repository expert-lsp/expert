defmodule Expert.Integrations.SemanticMetadata do
  @moduledoc false

  alias Expert.Integrations.SemanticMetadata.Completion
  alias Expert.Integrations.SemanticMetadata.CursorScope
  alias Expert.Integrations.SemanticMetadata.Indexer
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Search.Store
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  require Logger

  @integration_entries [type: :metadata, subtype: :integration]

  defdelegate complete(env), to: Completion

  @doc """
  Finds all semantic metadata documents that may apply to the given cursor.

  For example, if the user writes

      from(u in User, wh|

  and there is a semantic metadata document like this

      %{
        contexts: [%{mfa: {Ecto.Query, :from, 2}, argument: 1, scope: :query_options}],
        scopes: %{query_options: %{entries: [%{kind: :keyword, name: :where}, ...]}}
      }

  this function will return that document because the cursor is in the argument `1` of
  a call to `Ecto.Query.from/2`.
  """
  def documents_at(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    with {:ok, [_ | _] = lookups} <-
           read(Store.prefix(project, Indexer.lookup_subject_prefix(), @integration_entries)),
         cursor_path = Ast.cursor_path(analysis, position),
         lookups =
           Enum.filter(lookups, &at_cursor?(&1, cursor_path, analysis.document.language_id)),
         {:ok, documents} <- looked_up_documents(project, lookups) do
      {:ok, documents, cursor_path}
    else
      {:ok, []} -> {:ok, [], nil}
      {:error, _reason} = error -> error
    end
  end

  def cursor(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    with {:ok, [_ | _] = documents, cursor_path} <- documents_at(project, analysis, position),
         {:ok, env} <- Env.new(project, analysis, position),
         false <- Env.in_context?(env, :comment) or Env.in_context?(env, :string),
         {:ok, scope} <- CursorScope.at(env, cursor_path, documents) do
      {identifier, range} = identifier_at(env)

      {:ok, %{scope: scope, env: env, identifier: identifier, range: range}}
    else
      _ -> :error
    end
  end

  def hover({:ok, %{scope: scope, identifier: identifier, env: env, range: range}}) do
    with %{} = entry <- Enum.find(scope.entries, &(Completion.entry_name(&1) == identifier)),
         documentation when documentation != "" <- Completion.documentation(entry, env.project) do
      [{documentation, range}]
    else
      _error -> []
    end
  end

  def hover(:error), do: []

  # The cursor path has no node for a sigil around plain text, so we read every sigil.
  defp at_cursor?(%Entry{subject: subject}, cursor_path, language_id) do
    calls = for name <- CursorScope.call_names(cursor_path), do: {:call, name}

    String.starts_with?(subject, Indexer.lookup_subject({:sigil, ""})) or
      subject in Enum.map([{:language, language_id} | calls], &Indexer.lookup_subject/1)
  end

  defp looked_up_documents(_project, []), do: {:ok, []}

  defp looked_up_documents(project, lookups) do
    subjects =
      for %Entry{metadata: %{payload: key}} <- lookups,
          uniq: true,
          do: Indexer.document_subject(key)

    with {:ok, entries} <- read(Store.exact_many(project, subjects, @integration_entries)),
         do: {:ok, documents(entries)}
  end

  defp documents(entries),
    do: for(%Entry{metadata: %{payload: document}} <- entries, do: document)

  # The store answers `[]` while it is not ready.
  defp read({:ok, entries}), do: {:ok, entries}
  defp read([]), do: {:ok, []}

  defp read({:error, reason} = error) do
    Logger.warning("Could not read semantic metadata: #{inspect(reason)}")
    error
  end

  defp identifier_at(%Env{} = env) do
    position = Positions.fragment_cursor(env.document, env.position)

    with {:ok,
          %{begin: {begin_line, begin_column}, context: context, end: {end_line, end_column}}} <-
           Ast.surround_context(env.analysis, position),
         {identifier, start_column} <- identifier(context, begin_column, end_column) do
      range =
        Range.new(
          Position.new(env.document, begin_line, start_column),
          Position.new(env.document, end_line, end_column)
        )

      {identifier, range}
    else
      _ -> {nil, nil}
    end
  end

  defp identifier({:dot, _base, chars}, _begin_column, end_column),
    do: {to_string(chars), end_column - length(chars)}

  defp identifier({:unquoted_atom, chars}, begin_column, _end_column),
    do: {to_string(chars), begin_column + 1}

  defp identifier({context, chars}, begin_column, _end_column)
       when context in [:alias, :key, :local_call, :local_or_var],
       do: {to_string(chars), begin_column}

  defp identifier(_context, _begin_column, _end_column), do: nil
end
