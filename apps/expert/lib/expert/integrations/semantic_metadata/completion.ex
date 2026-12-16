defmodule Expert.Integrations.SemanticMetadata.Completion do
  @moduledoc false

  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Expert.Integrations.SemanticMetadata.CursorScope
  alias Expert.Integrations.SemanticMetadata.Handlers
  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Ast.Env
  alias Forge.CodeIntelligence.Docs
  alias Forge.Completion.Candidate
  alias Forge.Formats

  @calls %{
    callback: {Candidate.Callback, :callback},
    function: {Candidate.Function, :function},
    macro: {Candidate.Macro, :macro},
    typespec: {Candidate.Typespec, :type}
  }

  def complete(%Env{} = env) do
    with false <- Env.in_context?(env, :comment),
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

  defp existing_keyword?(%{kind: :keyword, name: name}, existing),
    do: Atom.to_string(name) in existing

  defp existing_keyword?(_entry, _existing), do: false

  defp merge(_static, %Result{mode: :delegate} = delegation), do: delegation
  defp merge([], %Result{} = provided), do: provided

  defp merge(static, %Result{} = provided),
    do: %Result{provided | candidates: static ++ provided.candidates, incomplete?: true}

  defp items(entries, %Env{} = env) do
    docs = module_docs(entries, env.project)
    calls = calls(entries, docs, env)

    for entry <- entries, do: candidate(entry, entry_documentation(entry, docs), calls)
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
    Map.get(docs[module], {type, name, arity}, %Docs.Entry{signature: [], metadata: %{}})
  end

  def documentation(entry, project), do: entry_documentation(entry, module_docs([entry], project))

  def entry_name(%{mfa: {_module, name, _arity}}), do: Atom.to_string(name)
  def entry_name(%{kind: :keyword, name: name}), do: Atom.to_string(name)
  def entry_name(%{kind: :literal, value: value}) when is_atom(value), do: Atom.to_string(value)
  def entry_name(%{kind: :literal, value: value}), do: inspect(value)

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

  defp candidate(%{kind: kind, mfa: {module, name, arity}} = entry, documentation, calls)
       when is_map_key(@calls, kind) do
    {candidate_module, type} = Map.fetch!(@calls, kind)
    {metadata, {argument_names, parens?}} = Map.fetch!(calls, entry)

    candidate_module.new(%{
      args_list: argument_names || placeholders(arity),
      arity: arity,
      doc: documentation,
      metadata: metadata,
      name: Atom.to_string(name),
      origin: Formats.module(module),
      parens?: parens?,
      summary: documentation,
      type: type,
      visibility: :public
    })
  end

  defp candidate(%{kind: kind, mfa: {module, name, arity}}, documentation, _calls) do
    %Candidate.Generic{
      label: "#{name}/#{arity}",
      filter_text: Atom.to_string(name),
      snippet: call_snippet(name, arity),
      detail: Formats.mfa(module, name, arity),
      documentation: documentation,
      kind: kind
    }
  end

  defp candidate(%{kind: :keyword, name: name}, documentation, _calls) do
    %Candidate.Generic{
      label: Atom.to_string(name),
      filter_text: Atom.to_string(name),
      snippet: "#{name}: $0",
      detail: "Keyword",
      documentation: documentation,
      kind: :field
    }
  end

  defp candidate(%{kind: :literal, value: value} = entry, documentation, _calls) do
    %Candidate.Generic{
      label: inspect(value),
      filter_text: entry_name(entry),
      insert_text: inspect(value),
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
      Map.new(entries, &{elem(&1, 0), Docs.Entry.from_docs_v1(module, &1)})
    else
      _ -> %{}
    end
  end

  defp placeholders(arity), do: Enum.map(1..arity//1, &"arg#{&1}")
end
