defmodule Expert.CodeIntelligence.Completion do
  alias Expert.CodeIntelligence.Completion.Builder
  alias Expert.CodeIntelligence.Completion.Translatable
  alias Expert.CodeIntelligence.Hex
  alias Expert.Configuration
  alias Expert.EngineApi
  alias Expert.Integrations
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Expert.Integrations.SemanticMetadata.Positions
  alias Expert.Project.Intelligence
  alias Expert.Search.Store
  alias Expert.Search.Subject
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias Forge.Document.Changes
  alias Forge.Document.Edit
  alias Forge.Document.Position
  alias Forge.Project
  alias Forge.Search.Indexer.Entry
  alias GenLSP.Enumerations.CompletionTriggerKind
  alias GenLSP.Structures.CompletionContext
  alias GenLSP.Structures.CompletionItem
  alias GenLSP.Structures.CompletionList

  require Logger

  def trigger_characters do
    [".", "@", "&", "%", "^", ":", "!", "-", "~", "/"]
  end

  @spec complete(Project.t(), Analysis.t(), Position.t(), CompletionContext.t()) ::
          CompletionList.t()
  def complete(
        %Project{} = project,
        %Analysis{} = analysis,
        %Position{} = position,
        %CompletionContext{} = context
      ) do
    complete(project, analysis, position, context, false)
  end

  defp complete(project, analysis, position, context, delegated?) do
    case Env.new(project, analysis, position) do
      {:ok, env} ->
        case SemanticMetadata.complete(env) do
          %Result{mode: :delegate} when delegated? ->
            complete_regular(context, env, %Result{})

          %Result{mode: :delegate, delegate: delegated_source} ->
            {delegated_analysis, delegated_position} =
              Positions.delegated(analysis, delegated_source, position)

            project
            |> complete(delegated_analysis, delegated_position, context, true)
            |> to_original_document(delegated_analysis.document, analysis.document)

          semantic_result ->
            complete_regular(context, env, semantic_result)
        end

      {:error, _} = error ->
        Logger.error("Failed to build completion env #{inspect(error)}")
        maybe_to_completion_list()
    end
  end

  defp complete_regular(context, %Env{project: project} = env, %Result{} = semantic_result) do
    hex_context =
      if Hex.project_file?(project, env.document) do
        case Hex.Context.detect(env.analysis, env.position) do
          {:ok, ctx} -> ctx
          :error -> nil
        end
      end

    hex_items = hex_items_for_context(hex_context, project, env)

    {regular_items, contextual_incomplete?} =
      semantic_completions(project, env, context, semantic_result)

    all = hex_items ++ regular_items
    log_candidates(all)

    if not is_nil(hex_context) or contextual_incomplete? do
      %CompletionList{items: all, is_incomplete: true}
    else
      maybe_to_completion_list(all)
    end
  end

  defp to_original_document(%CompletionList{items: items} = list, delegated, document),
    do: %CompletionList{list | items: to_original_document(items, delegated, document)}

  defp to_original_document(items, delegated, document) when is_list(items),
    do: Enum.map(items, &item_to_original_document(&1, delegated, document))

  defp item_to_original_document(
         %CompletionItem{text_edit: %Changes{edits: %Edit{range: range} = edit}} = item,
         delegated,
         document
       ) do
    edit = %Edit{edit | range: Positions.from_delegated(range, delegated, document)}
    %CompletionItem{item | text_edit: Changes.new(document, edit)}
  end

  defp item_to_original_document(item, _delegated, _document), do: item

  defp hex_items_for_context(nil, _project, _env), do: []

  defp hex_items_for_context(ctx, %Project{} = project, %Env{} = env) when is_map(ctx) do
    ctx
    |> Hex.candidates_for_context(project)
    |> Enum.map(&Translatable.translate(&1, Builder, env))
  end

  defp log_candidates(candidates) do
    log_iolist =
      Enum.reduce(candidates, ["Emitting Completions: ["], fn %CompletionItem{} = completion,
                                                              acc ->
        name = Map.get(completion, :label)
        kind = completion |> Map.get(:kind, :unknown) |> to_string()

        [acc, [kind, ":", name], " "]
      end)

    Logger.info([log_iolist, "]"])
  end

  defp semantic_completions(_project, env, _context, %Result{mode: :override} = result),
    do: {translate_semantic_candidates(result.candidates, env), result.incomplete?}

  defp semantic_completions(project, env, context, %Result{} = result) do
    items = translate_semantic_candidates(result.candidates, env)
    labels = MapSet.new(items, & &1.label)
    {other_items, incomplete?} = completions(project, env, context)

    {Enum.map(items, &Builder.set_sort_scope(&1, "000")) ++
       Enum.reject(other_items, &MapSet.member?(labels, &1.label)),
     incomplete? or result.incomplete?}
  end

  defp completions(%Project{} = project, %Env{} = env, %CompletionContext{} = context) do
    case Integrations.complete(env) do
      {:override, candidates, incomplete?, _transforms} ->
        {translate_contextual_candidates(candidates, env), incomplete?}

      {:augment, candidates, incomplete?, transforms} ->
        contextual_items = translate_contextual_candidates(candidates, env)
        ordinary_items = project |> ordinary_completions(env, context) |> transform(transforms)
        augment(contextual_items, ordinary_items, incomplete?)

      :ignore ->
        {ordinary_completions(project, env, context), false}
    end
  end

  defp translate_contextual_candidates(candidates, env) do
    Enum.flat_map(candidates, fn {candidate, transforms} ->
      case Translatable.translate(candidate, Builder, env) do
        :skip -> []
        items -> items |> List.wrap() |> transform(transforms)
      end
    end)
  end

  defp transform(items, transforms) do
    Enum.reduce(transforms, items, fn
      :wrap_list, items -> Enum.map(items, &wrap_list_item/1)
    end)
  end

  defp wrap_list_item(
         %CompletionItem{text_edit: %Changes{edits: %Edit{text: text} = edit} = changes} = item
       ) do
    %CompletionItem{item | text_edit: %Changes{changes | edits: %Edit{edit | text: "[#{text}]"}}}
  end

  defp wrap_list_item(item), do: item

  defp translate_semantic_candidates(candidates, env) do
    hint_start =
      case Code.Fragment.cursor_context(env.prefix) do
        # nothing typed: from(User, |
        :expr -> env.position.character
        # nothing typed after the name of a call: from(|
        {:local_call, _name} -> env.position.character
        # an alias with its qualifier: Ecto.En|
        {:alias, alias} -> env.position.character - length(alias)
        _context -> nil
      end

    candidates
    |> Enum.flat_map(fn candidate ->
      case Translatable.translate(candidate, Builder, env) do
        :skip -> []
        items -> items |> List.wrap() |> Enum.map(&replace_hint(&1, candidate, hint_start))
      end
    end)
    |> Enum.uniq_by(&{&1.label, &1.kind})
  end

  defp replace_hint(item, _candidate, nil), do: item
  defp replace_hint(item, %Candidate.Generic{range: {_, _, _}}, _hint_start), do: item

  defp replace_hint(
         %CompletionItem{text_edit: %Changes{edits: %Edit{range: range} = edit} = changes} = item,
         _candidate,
         hint_start
       ) do
    start = Position.new(changes.document, range.start.line, hint_start)
    edit = %Edit{edit | range: %{range | start: start}}
    %CompletionItem{item | text_edit: Changes.new(changes.document, edit)}
  end

  defp replace_hint(item, _candidate, _hint_start), do: item

  defp augment(items, ordinary_items, incomplete?) do
    items = Enum.map(items, &Builder.set_sort_scope(&1, "000"))
    {Enum.uniq_by(items ++ ordinary_items, &{&1.label, &1.kind}), incomplete?}
  end

  # Only semantic metadata completes after a slash, as in `~p"/|"`.
  defp ordinary_completions(_project, _env, %CompletionContext{trigger_character: "/"}), do: []

  defp ordinary_completions(project, env, context) do
    prefix_tokens = Env.prefix_tokens(env, 1)

    cond do
      prefix_tokens == [] or not should_emit_completions?(env) ->
        []

      should_emit_do_end_snippet?(env) ->
        do_end_snippet = "do\n  $0\nend"

        env
        |> Builder.snippet(
          do_end_snippet,
          label: "do/end block",
          filter_text: "do"
        )
        |> List.wrap()

      true ->
        {candidates, lookups} = EngineApi.complete(project, env)

        lookups
        |> Enum.reduce(candidates, &add_indexed(&1, &2, env))
        |> to_completion_items(project, env, context)
    end
  end

  # The engine only knows compiled code. The index also has the modules and
  # functions that aren't compiled yet.
  defp add_indexed({:modules, prefix, hint}, candidates, env) do
    known = MapSet.new(candidates, &Map.get(&1, :full_name))

    defined =
      for full_name <-
            env.project |> Store.module_names(prefix <> String.slice(hint, 0, 1)) |> entries(),
          full_name not in known,
          name = String.replace_prefix(full_name, prefix, ""),
          Candidate.matches?(name, hint) do
        %Candidate.Module{name: name, full_name: full_name, metadata: %{}}
      end

    candidates = candidates ++ defined

    structs =
      defined_structs(env.project, for(%Candidate.Module{full_name: n} <- candidates, do: n))

    Enum.map(candidates, fn
      %Candidate.Module{} = module ->
        if module.full_name in structs,
          do: struct(Candidate.Struct, Map.from_struct(module)),
          else: module

      candidate ->
        candidate
    end)
  end

  defp add_indexed({:functions, module, hint, visibilities}, candidates, env) do
    # Later entries replace earlier ones, so the first clause must come last
    defined =
      for %Entry{type: {kind, visibility}} = entry <-
            env.project
            |> Store.in_module(module, String.slice(hint, 0, 1))
            |> entries()
            |> Enum.reverse(),
          kind in [:function, :macro],
          visibility in visibilities,
          [name, arity] = Regex.run(~r"([^.]+)/(\d+)$", entry.subject, capture: :all_but_first),
          Candidate.matches?(name, arity, hint),
          into: %{},
          do: {{name, String.to_integer(arity)}, {kind, visibility, entry.metadata[:arguments]}}

    candidates =
      Enum.map(candidates, fn
        %{origin: ^module, argument_names: nil, name: name, arity: arity} = candidate ->
          case defined do
            %{{^name, ^arity} => {_kind, _visibility, arguments}} ->
              %{candidate | argument_names: arguments}

            _ ->
              candidate
          end

        candidate ->
          candidate
      end)

    known = for %{origin: ^module, name: name, arity: arity} <- candidates, do: {name, arity}
    candidates ++ defined_callables(Map.drop(defined, known), module, env)
  end

  defp defined_callables(defined, _module, _env) when defined == %{}, do: []

  defp defined_callables(defined, module, env) do
    callables = for {{name, arity}, _definition} <- defined, do: {name, arity, nil}

    env.project
    |> EngineApi.callables(env.document.path, callables)
    |> Enum.zip_with(defined, fn {_names, parens?},
                                 {{name, arity}, {kind, visibility, arguments}} ->
      struct(if(kind == :macro, do: Candidate.Macro, else: Candidate.Function),
        name: name,
        arity: arity,
        argument_names: arguments,
        origin: module,
        type: kind,
        visibility: visibility,
        metadata: %{},
        parens?: parens?
      )
    end)
  end

  defp defined_structs(project, names) do
    for entry <-
          project |> Store.exact_many(names, type: :struct, subtype: :definition) |> entries(),
        do: Subject.key(entry.subject)
  end

  defp entries({:ok, entries}), do: entries
  defp entries(_error), do: []

  defp should_emit_completions?(%Env{} = env) do
    if inside_comment?(env) or inside_string?(env) or inside_sigil?(env) or
         multi_letter_sigil_name?(env) do
      false
    else
      always_emit_completions?() or has_meaningful_completions?(env)
    end
  end

  defp always_emit_completions? do
    # If VS Code receives an empty completion list, it will never issue
    # a new request, even if `is_incomplete: true` is specified.
    # https://github.com/lexical-lsp/lexical/issues/400
    Configuration.vscode_family?()
  end

  defp has_meaningful_completions?(%Env{} = env) do
    case Code.Fragment.cursor_context(env.prefix) do
      :none ->
        false

      {:unquoted_atom, name} ->
        length(name) > 1

      {:local_or_var, name} ->
        local_length = length(name)
        surround_begin = max(1, env.position.character - local_length)

        local_length > 1 or has_surround_context?(env.prefix, 1, surround_begin)

      _ ->
        true
    end
  end

  defp multi_letter_sigil_name?(env) do
    env.prefix =~ ~r/(^|[^<=~])~[A-Z][A-Z0-9]+$/
  end

  defp inside_comment?(env) do
    Env.in_context?(env, :comment)
  end

  defp inside_string?(env) do
    Env.in_context?(env, :string)
  end

  defp inside_sigil?(env) do
    Env.in_context?(env, :sigil) and
      not EngineApi.heex_template?(env.project, env.analysis, env.position)
  end

  defp has_surround_context?(fragment, line, column)
       when is_binary(fragment) and line >= 1 and column >= 1 do
    Code.Fragment.surround_context(fragment, {line, column}) != :none
  end

  # We emit a do/end snippet if the prefix token is the do operator or 'd', and
  # there is a space before the token preceding it on the same line. This
  # handles situations like `@do|` where a do/end snippet would be invalid.
  defguardp valid_do_prefix(kind, value)
            when (kind === :identifier and value === ~c"d") or
                   (kind === :operator and value === :do)

  defguardp space_before_preceding_token(do_col, preceding_col)
            when do_col - preceding_col > 1

  defp should_emit_do_end_snippet?(%Env{} = env) do
    prefix_tokens = Env.prefix_tokens(env, 2)

    valid_prefix? =
      match?(
        [{kind, value, {line, do_col}}, {_, _, {line, preceding_col}}]
        when space_before_preceding_token(do_col, preceding_col) and
               valid_do_prefix(kind, value),
        prefix_tokens
      )

    valid_prefix? and Env.empty?(env.suffix)
  end

  defp to_completion_items(
         candidates,
         %Project{} = project,
         %Env{} = env,
         %CompletionContext{} = context
       ) do
    for candidate <- candidates,
        applies_to_context?(project, candidate, context),
        applies_to_env?(env, candidate),
        %CompletionItem{} = item <-
          candidate |> Translatable.translate(Builder, env) |> List.wrap() do
      item
    end
  end

  # A struct literal is also valid in a type
  defp applies_to_env?(_env, %Candidate.StructField{call?: false}), do: true

  defp applies_to_env?(%Env{} = env, %struct_module{} = result) do
    cond do
      Env.in_context?(env, :struct_reference) ->
        struct_reference_completion?(result, env)

      Env.in_context?(env, :bitstring) ->
        struct_module in [Candidate.BitstringOption, Candidate.Variable]

      Env.in_context?(env, :alias) ->
        struct_module in [
          Candidate.Behaviour,
          Candidate.Module,
          Candidate.Protocol,
          Candidate.Struct
        ]

      Env.in_context?(env, :use) ->
        # only allow modules that define __using__ in a use statement
        usable?(env, result)

      Env.in_context?(env, :impl) ->
        # only allow behaviour modules after @impl
        behaviour?(env, result)

      Enum.any?([:spec, :type, :callback, :macrocallback], &Env.in_context?(env, &1)) ->
        typespec_or_type_candidate?(result, env)

      true ->
        struct_module != Candidate.Typespec
    end
  end

  defp usable?(%Env{} = env, completion) do
    # returns true if the given completion is or is a parent of
    # a module that defines __using__
    case completion do
      %{full_name: full_name} ->
        with_prefix =
          EngineApi.modules_with_prefix(
            env.project,
            full_name,
            {Kernel, :macro_exported?, [:__using__, 1]}
          )

        not Enum.empty?(with_prefix)

      _ ->
        false
    end
  end

  defp behaviour?(%Env{} = env, completion) do
    # returns true if the given completion is or is a parent of
    # a module that is a behaviour

    case completion do
      %{full_name: full_name} ->
        with_prefix =
          EngineApi.modules_with_prefix(
            env.project,
            full_name,
            {Kernel, :function_exported?, [:behaviour_info, 1]}
          )

        not Enum.empty?(with_prefix)

      _ ->
        false
    end
  end

  defp struct_reference_completion?(%Candidate.Struct{}, _) do
    true
  end

  defp struct_reference_completion?(%Candidate.Module{} = module, %Env{} = env) do
    Intelligence.defines_struct?(env.project, module.full_name, to: :great_grandchild)
  end

  defp struct_reference_completion?(%Candidate.Macro{name: "__MODULE__"}, _) do
    true
  end

  defp struct_reference_completion?(_, _) do
    false
  end

  defp typespec_or_type_candidate?(%struct_module{}, _)
       when struct_module in [
              Candidate.Behaviour,
              Candidate.Module,
              Candidate.ModuleAttribute,
              Candidate.Protocol,
              Candidate.Struct,
              Candidate.Typespec
            ] do
    true
  end

  defp typespec_or_type_candidate?(%Candidate.Function{} = function, %Env{} = env) do
    case EngineApi.expand_alias(env.project, [:__MODULE__], env.analysis, env.position) do
      {:ok, expanded} ->
        expanded == function.origin

      _error ->
        false
    end
  end

  defp typespec_or_type_candidate?(_, _) do
    false
  end

  defp applies_to_context?(%Project{} = project, result, %CompletionContext{} = context) do
    struct_completion? =
      context.trigger_kind == CompletionTriggerKind.trigger_character() and
        context.trigger_character == "%"

    if struct_completion? do
      case result do
        %Candidate.Module{} = result ->
          Intelligence.defines_struct?(project, result.full_name, from: :child, to: :child)

        %Candidate.Struct{} ->
          true

        _other ->
          false
      end
    else
      true
    end
  end

  defp maybe_to_completion_list(items \\ [])

  defp maybe_to_completion_list([]) do
    %CompletionList{items: [], is_incomplete: true}
  end

  defp maybe_to_completion_list(items), do: items
end
