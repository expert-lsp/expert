defmodule Expert.Integrations.SemanticMetadata.Completion do
  @moduledoc false

  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Expert.Integrations.SemanticMetadata.CursorScope
  alias Expert.Integrations.SemanticMetadata.Handlers
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Subject
  alias Forge.Ast.Env
  alias Forge.CodeIntelligence.Docs
  alias Forge.Completion.Candidate

  @calls %{
    "callback" => {Candidate.Callback, :callback},
    "macrocallback" => {Candidate.Macrocallback, :macrocallback},
    "function" => {Candidate.Function, :function},
    "macro" => {Candidate.Macro, :macro},
    "typespec" => {Candidate.Typespec, :type}
  }

  @kinds Map.new(Candidate.Generic.kinds(), &{Atom.to_string(&1), &1})

  def complete(%Env{} = env) do
    with false <- CursorScope.in_context?(env, [:comment]),
         {:ok, [_ | _] = documents, cursor_path} <-
           SemanticMetadata.documents_at(env.project, env.analysis, env.position),
         [_ | _] = scopes <- CursorScope.at(env, cursor_path, documents) do
      complete_scopes(scopes, cursor_path, env)
    else
      _ -> %Result{}
    end
  end

  # A call handler that overrides completion also overrides the language scopes.
  defp complete_scopes(scopes, cursor_path, env) do
    {language, innermost} =
      Enum.split_with(scopes, &match?(%CursorScope{target: nil, sigil: nil}, &1))

    case Handlers.complete(innermost, cursor_path, env) do
      %Result{mode: :augment} = provided ->
        provided = Handlers.combine([provided, Handlers.complete(language, cursor_path, env)])
        merge(static_candidates(scopes, env), provided)

      provided ->
        merge(static_candidates(innermost, env), provided)
    end
  end

  defp static_candidates(scopes, %Env{} = env) do
    if Env.in_context?(env, :string) or
         match?({:dot, _, _}, Code.Fragment.cursor_context(env.prefix)) do
      []
    else
      existing_keywords = CursorScope.existing_keywords(scopes)
      hint = env |> hint() |> String.downcase()

      entries =
        for entry <- CursorScope.entries(scopes),
            not existing_keyword?(entry, existing_keywords),
            entry |> entry_name() |> String.downcase() |> String.starts_with?(hint),
            do: entry

      items(entries, env)
    end
  end

  defp existing_keyword?(entry, existing),
    do: entry.kind == "keyword" and entry.name in existing

  defp merge(_static, %Result{mode: :delegate} = delegation), do: delegation

  defp merge([], %Result{} = provided), do: provided

  defp merge(static, %Result{} = provided),
    do: %Result{provided | candidates: static ++ provided.candidates, incomplete?: true}

  defp items(entries, %Env{} = env) do
    docs = module_docs(entries, env.project)
    printed = Map.merge(calls(entries, docs, env), atoms(entries, env.project))

    for entry <- entries, do: candidate(entry, entry_documentation(entry, docs), printed)
  end

  defp atoms(entries, project) do
    case for(%{value: {:atom, name}} = entry <- entries, do: {entry, name}) do
      [] ->
        %{}

      atoms ->
        {entries, names} = Enum.unzip(atoms)
        entries |> Enum.zip(EngineApi.print_atoms(project, names)) |> Map.new()
    end
  end

  defp calls(entries, docs, %Env{} = env) do
    case for(
           %{kind: kind} = entry when is_map_key(@calls, kind) <- entries,
           do: {entry, docs_entry(entry, docs)}
         ) do
      [] ->
        %{}

      calls ->
        callables =
          for {%{mfa: {_module, name, arity}}, %Docs.Entry{signature: signature}} <- calls,
              do: {name, arity, List.first(signature)}

        env.project
        |> EngineApi.callables(env.document.path, callables)
        |> Enum.zip_with(calls, fn formatted, {entry, %Docs.Entry{metadata: metadata}} ->
          {entry, {metadata, formatted}}
        end)
        |> Map.new()
    end
  end

  defp docs_entry(%{kind: kind, mfa: {module, name, arity}}, docs) do
    {_candidate_module, type} = Map.fetch!(@calls, kind)

    Map.get(docs[module], {Atom.to_string(type), name, arity}, %Docs.Entry{
      signature: [],
      metadata: %{}
    })
  end

  def documentation(entry, project), do: entry_documentation(entry, module_docs([entry], project))

  def entry_name(%{mfa: {_module, name, _arity}}), do: name
  def entry_name(%{kind: "keyword", name: name}), do: name
  def entry_name(%{kind: "literal", value: {:atom, name}}), do: name
  def entry_name(%{kind: "literal", value: value}), do: inspect(value)

  def hint(%Env{} = env) do
    case Code.Fragment.cursor_context(env.prefix) do
      {context, chars} when context in [:alias, :local_or_var, :unquoted_atom] ->
        to_string(chars)

      {context, _base, chars} when context in [:alias, :dot] ->
        to_string(chars)

      _context ->
        ""
    end
  end

  defp candidate(%{kind: kind, mfa: {module, name, arity}} = entry, documentation, printed)
       when is_map_key(@calls, kind) do
    {candidate_module, type} = Map.fetch!(@calls, kind)
    {metadata, {argument_names, parens?}} = Map.fetch!(printed, entry)

    struct(candidate_module,
      argument_names: argument_names || placeholders(arity),
      arity: arity,
      doc: documentation,
      metadata: metadata,
      name: name,
      origin: Subject.module(module),
      parens?: parens?,
      summary: documentation,
      type: type,
      visibility: :public
    )
  end

  defp candidate(%{kind: kind, mfa: {module, name, arity}}, documentation, _printed) do
    %Candidate.Generic{
      label: "#{name}/#{arity}",
      filter_text: name,
      snippet: call_snippet(name, arity),
      detail: Subject.mfa(Subject.module(module), name, arity),
      documentation: documentation,
      kind: Map.get(@kinds, kind, :text)
    }
  end

  defp candidate(%{kind: "keyword", name: name}, documentation, _printed) do
    %Candidate.Generic{
      label: name,
      filter_text: name,
      snippet: "#{name}: $0",
      detail: "Keyword",
      documentation: documentation,
      kind: :field
    }
  end

  defp candidate(%{kind: "literal", value: value} = entry, documentation, printed) do
    literal = Map.get_lazy(printed, entry, fn -> inspect(value) end)

    %Candidate.Generic{
      label: literal,
      filter_text: entry_name(entry),
      insert_text: literal,
      detail: "Value",
      documentation: documentation,
      kind: :enum_member
    }
  end

  defp call_snippet(name, arity) do
    arguments =
      arity
      |> placeholders()
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {argument, index} -> "${#{index}:#{argument}}" end)

    "#{name}(#{arguments})"
  end

  defp module_docs(entries, project) do
    call_modules =
      for %{kind: kind, mfa: {module, _name, _arity}} when is_map_key(@calls, kind) <- entries,
          do: module

    doc_modules = for %{doc: {module, _kind, _name, _arity}} <- entries, do: module

    for module <- Enum.uniq(call_modules ++ doc_modules),
        into: %{},
        do: {module, beam_docs(project, module)}
  end

  defp entry_documentation(%{doc: doc}, _docs) when is_binary(doc), do: doc

  defp entry_documentation(%{doc: {module, kind, name, arity}}, docs) do
    case docs[module][{kind, name, arity}] do
      %Docs.Entry{doc: documentation} when is_binary(documentation) -> documentation
      _entry -> ""
    end
  end

  defp entry_documentation(_entry, _docs), do: ""

  defp beam_docs(project, module) do
    with path when is_binary(path) <- ModuleRegistry.beam_path(project, module),
         {:docs_v1, _anno, _language, _format, _module_doc, _metadata, entries} <-
           Code.fetch_docs(path) do
      Map.new(entries, fn {{kind, name, arity}, _, _, _, _} = entry ->
        {{Atom.to_string(kind), Atom.to_string(name), arity},
         Docs.Entry.from_docs_v1(module, entry)}
      end)
    else
      _ -> %{}
    end
  end

  defp placeholders(arity), do: Enum.map(1..arity//1, &"arg#{&1}")
end
