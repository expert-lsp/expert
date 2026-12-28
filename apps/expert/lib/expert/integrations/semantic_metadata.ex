defmodule Expert.Integrations.SemanticMetadata do
  @moduledoc false

  alias Expert.Integrations
  alias Expert.Integrations.SemanticMetadata.Completion
  alias Expert.Integrations.SemanticMetadata.CursorScope
  alias Expert.Integrations.SemanticMetadata.Entity
  alias Expert.Integrations.SemanticMetadata.Handlers
  alias Expert.Integrations.SemanticMetadata.Indexer
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Integrations.SemanticMetadata.Source
  alias Expert.Search.Store
  alias Expert.Search.Subject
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
  a call to `Ecto.Query.from/2`. Documents come with the key that they are stored
  under, which starts with the module that publishes them.
  """
  def documents_at(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    own =
      for document <- Integrations.documents(),
          language?(document, analysis.document.language_id),
          do: {"expert", document}

    with {:ok, lookups} <-
           read(Store.prefix(project, Indexer.lookup_subject_prefix(), @integration_entries)),
         true <- lookups != [] or own != [],
         cursor_path = Ast.cursor_path(analysis, position),
         lookups =
           Enum.filter(lookups, &at_cursor?(&1, cursor_path, analysis.document.language_id)),
         {:ok, documents} <- looked_up_documents(project, lookups) do
      {:ok, documents ++ own, cursor_path}
    else
      false -> {:ok, [], nil}
      {:error, _reason} = error -> error
    end
  end

  def cursor(%Project{} = project, %Analysis{} = analysis, %Position{} = position) do
    case cursor_at(project, analysis, position) do
      # Only the code of a template is delegated, so the calls of other code resolve on request.
      %{scopes: scopes} = cursor ->
        if Enum.any?(scopes, &(&1.target == nil)),
          do: {:ok, resolved(cursor)},
          else: {:ok, cursor}

      nil ->
        :error
    end
  end

  defp resolved(%{env: %Env{} = env} = cursor) do
    case Handlers.resolve(cursor) do
      {:delegate, source} ->
        {elixir, at} = Positions.delegated(env.analysis, source, env.position)
        # Collect scopes from the delegated source without following another delegation.
        delegated = cursor_at(env.project, elixir, at)
        %{cursor | resolution: {:delegate, elixir, at}, delegated: delegated}

      resolution ->
        %{cursor | resolution: resolution}
    end
  end

  defp cursor_at(project, analysis, position) do
    with {:ok, [_ | _] = documents, cursor_path} <- documents_at(project, analysis, position),
         {:ok, env} <- Env.new(project, analysis, position),
         false <- CursorScope.in_context?(env, [:comment, :string]),
         [_ | _] = scopes <- CursorScope.at(env, cursor_path, documents) do
      {identifier, range} = identifier_at(env)

      %{
        scopes: scopes,
        cursor_path: cursor_path,
        env: env,
        identifier: identifier,
        range: range,
        resolution: nil,
        delegated: nil
      }
    else
      _ -> nil
    end
  end

  def hover({:ok, %{delegated: %{} = delegated} = cursor}) do
    hovers(cursor) ++
      for {markdown, range} <- hovers(delegated),
          do:
            {markdown,
             Positions.from_delegated(range, delegated.env.document, cursor.env.document)}
  end

  def hover({:ok, cursor}), do: hovers(cursor)
  def hover(:error), do: []

  def definition({:ok, %{delegated: %{} = delegated} = cursor}),
    do: Handlers.definition(cursor) ++ Handlers.definition(delegated)

  def definition({:ok, cursor}), do: Handlers.definition(cursor)
  def definition(:error), do: []

  def resolve({:ok, %{resolution: nil} = cursor}), do: resolve({:ok, resolved(cursor)})

  def resolve({:ok, %{delegated: %{} = delegated} = cursor}) do
    case Handlers.resolve(delegated) do
      {:entity, entity, range} ->
        {:entity, entity,
         Positions.from_delegated(range, delegated.env.document, cursor.env.document)}

      _ ->
        cursor.resolution
    end
  end

  def resolve({:ok, %{resolution: resolution}}), do: resolution
  def resolve(:error), do: :ignore

  def signature_help({:ok, %{delegated: %{} = delegated} = cursor}),
    do: Handlers.signature_help(cursor) ++ Handlers.signature_help(delegated)

  def signature_help({:ok, cursor}), do: Handlers.signature_help(cursor)
  def signature_help(:error), do: []

  def delegated_source({:ok, %{resolution: {:delegate, analysis, position}}}),
    do: {analysis.document, position}

  def delegated_source(_cursor), do: nil

  def references(%Project{} = project, entity) do
    subject = Indexer.lookup_subject({:handlers, :references})

    with {:ok, [_ | _] = lookups} <- read(Store.exact(project, subject, @integration_entries)),
         {:ok, documents} <- looked_up_documents(project, lookups),
         %{} = entity <- Entity.to_spec(project, entity) do
      documents = for {_key, document} <- documents, do: document
      calls = context_calls(project, documents)

      for document <- documents,
          [_ | _] = files <- [files(project, document, calls)],
          handlers = Handlers.document_handlers(document, :references),
          location <- Handlers.references(handlers, project, entity, files),
          do: location
    else
      _ -> []
    end
  end

  defp hovers(cursor), do: Handlers.hover(cursor) ++ entry_hovers(cursor)

  defp entry_hovers(%{scopes: scopes, identifier: identifier, env: env, range: range}) do
    with %{} = entry <-
           scopes
           |> CursorScope.entries()
           |> Enum.find(&(Completion.entry_name(&1) == identifier)),
         documentation when documentation != "" <- Completion.documentation(entry, env.project) do
      [{documentation, range}]
    else
      _error -> []
    end
  end

  defp context_calls(project, documents) do
    subjects =
      for document <- documents,
          %{mfa: {module, function, arity}} <- document.contexts,
          into: %{},
          do: {Subject.mfa(Subject.module(module), function, arity), {module, function, arity}}

    case Store.exact_many(project, Map.keys(subjects), subtype: :reference) do
      {:ok, entries} -> Enum.group_by(entries, &Map.fetch!(subjects, &1.subject))
      _error -> %{}
    end
  end

  # A file can match a call and a sigil, so we merge its two entries.
  defp files(project, document, calls) do
    (calls_of(calls, document) ++ Source.files(project, document))
    |> Enum.group_by(& &1.path)
    |> Enum.sort()
    |> Enum.map(fn {_path, entries} -> Enum.reduce(entries, &Map.merge/2) end)
  end

  defp calls_of(calls, document) do
    for %{mfa: target} <- document.contexts,
        %Entry{path: path, range: range} <- Map.get(calls, target, []),
        uniq: true do
      {path, %{position: Map.take(range.start, [:line, :character]), target: target}}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map(fn {path, calls} -> %{path: path, calls: Enum.sort(calls)} end)
  end

  # Expert's own documents aren't in the index, so we match their languages here.
  defp language?(document, language_id),
    do: Enum.any?(document.contexts, &match?(%{language_id: ^language_id}, &1))

  # The cursor path has no node for a sigil around plain text, so we read every sigil.
  defp at_cursor?(%Entry{subject: subject}, cursor_path, language_id) do
    calls = for name <- CursorScope.call_names(cursor_path), do: {:call, name}

    String.starts_with?(subject, Indexer.lookup_subject({:sigil, ""})) or
      subject in Enum.map([{:language, language_id} | calls], &Indexer.lookup_subject/1)
  end

  defp looked_up_documents(_project, []), do: {:ok, []}

  defp looked_up_documents(project, lookups) do
    keys =
      for %Entry{metadata: %{payload: key}} <- lookups,
          into: %{},
          do: {Indexer.document_subject(key), key}

    with {:ok, entries} <- read(Store.exact_many(project, Map.keys(keys), @integration_entries)),
         do: {:ok, documents(entries, keys)}
  end

  # The same module can be in several directories, so we keep one document per key.
  defp documents(entries, keys) do
    entries
    |> Map.new(&{Map.fetch!(keys, &1.subject), &1.metadata.payload})
    |> Enum.sort()
  end

  # The store answers `[]` while it is not ready.
  defp read({:ok, entries}), do: {:ok, entries}
  defp read([]), do: {:ok, []}

  defp read({:error, reason} = error) do
    Logger.warning("Could not read semantic metadata: #{inspect(reason)}")
    error
  end

  defp identifier_at(%Env{} = env) do
    with {:ok,
          %{begin: {begin_line, begin_column}, context: context, end: {end_line, end_column}}} <-
           Ast.surround_context(env.analysis, env.position),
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
