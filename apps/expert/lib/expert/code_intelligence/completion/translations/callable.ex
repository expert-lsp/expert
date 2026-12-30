defmodule Expert.CodeIntelligence.Completion.Translations.Callable do
  alias Expert.CodeIntelligence.Completion.Builder
  alias Expert.CodeIntelligence.Completion.SortScope
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias GenLSP.Enumerations.CompletionItemKind

  @callables [Candidate.Function, Candidate.Macro, Candidate.Callback, Candidate.Typespec]

  @syntax_macros ~w(= == == === =~ .. ..// ! != !== &&)

  def completion(%_callable_module{name: name} = callable, %Env{} = env)
      when name in @syntax_macros do
    if String.ends_with?(env.prefix, "Kernel.") do
      do_completion(callable, env)
    else
      :skip
    end
  end

  def completion(%callable_module{arity: 0} = callable, %Env{} = env)
      when callable_module in @callables do
    if !Env.in_context?(env, :pipe) do
      do_completion(callable, env)
    end
  end

  def completion(%callable_module{} = callable, %Env{} = env)
      when callable_module in @callables do
    do_completion(callable, env)
  end

  # for a callable to be local, it must be defined in the current scope,
  # or be a callback.
  defp do_completion(callable, %Env{} = env) do
    add_args? = not String.contains?(env.suffix, "(")

    insert_text =
      if add_args? do
        callable_snippet(callable, env)
      else
        callable.name
      end

    tags =
      if Map.get(callable.metadata, :deprecated) do
        [GenLSP.Enumerations.CompletionItemTag.deprecated()]
      end

    kind =
      case callable do
        %Candidate.Typespec{} ->
          CompletionItemKind.type_parameter()

        _ ->
          CompletionItemKind.function()
      end

    detail =
      cond do
        callback?(callable) -> "(callback)"
        returns = callable.metadata[:returns] -> "(#{callable.type}) -> #{returns}"
        true -> "(#{callable.type})"
      end

    env
    |> Builder.snippet(insert_text,
      label: label(callable, env),
      kind: kind,
      detail: detail,
      sort_text: sort_text(callable),
      filter_text: "#{callable.name}",
      documentation: documentation(callable),
      tags: tags
    )
    |> maybe_boost(callable, env)
    |> resolvable(callable, env)
  end

  def capture_completions(%callable_module{} = callable, %Env{} = env)
      when callable_module in @callables do
    name_and_arity = name_and_arity(callable)

    complete_capture =
      env
      |> Builder.plain_text(name_and_arity,
        label: name_and_arity,
        kind: CompletionItemKind.function(),
        detail: "(Capture)",
        sort_text: sort_text(callable),
        filter_text: "#{callable.name}",
        documentation: documentation(callable)
      )
      |> maybe_boost(callable, env)
      |> resolvable(callable, env)

    call_capture =
      env
      |> Builder.snippet(callable_snippet(callable, env),
        label: label(callable, env),
        kind: CompletionItemKind.function(),
        detail: "(Capture with arguments)",
        sort_text: sort_text(callable),
        filter_text: "#{callable.name}",
        documentation: documentation(callable)
      )
      |> maybe_boost(callable, env)
      |> resolvable(callable, env)

    [complete_capture, call_capture]
  end

  defp resolvable(item, %Candidate.Typespec{}, _env), do: item

  # Reading specs for every item is slow, so the client resolves one item at a time
  defp resolvable(item, %{spec: nil, origin: module, name: name, arity: arity}, env)
       when is_binary(module) do
    data = %{"uri" => env.document.uri, "module" => module, "function" => name, "arity" => arity}
    Map.put(item, :data, data)
  end

  defp resolvable(item, _callable, _env), do: item

  defp argument_names(%_{arity: 0}, _env) do
    []
  end

  defp argument_names(%_{} = callable, %Env{} = env) do
    names = callable.argument_names || Enum.map(1..callable.arity, &"arg#{&1}")

    if Env.in_context?(env, :pipe), do: tl(names), else: names
  end

  defp callable_snippet(%_{} = callable, env) do
    argument_templates =
      callable
      |> argument_names(env)
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {name, index} ->
        "${#{index}:#{name}}"
      end)

    if callable.parens? do
      "#{callable.name}(#{argument_templates})"
    else
      "#{callable.name} #{argument_templates}"
    end
  end

  @default_functions ["module_info", "behaviour_info"]

  defp maybe_boost(item, callable, %Env{} = env) do
    position_module = env.position_module

    %_{
      name: name,
      origin: origin,
      metadata: metadata
    } = callable

    # elixir_sense suggests child_spec as a callback, though it's not formally one.
    deprecated? = Map.has_key?(metadata, :deprecated)
    local_priority = local_priority(callable, callback?(callable))

    cond do
      origin === "Kernel" or origin === "Kernel.SpecialForms" or name in @default_functions ->
        Builder.set_sort_scope(
          item,
          SortScope.global(deprecated?, local_priority(callable, false))
        )

      origin === position_module ->
        Builder.set_sort_scope(item, SortScope.local(deprecated?, local_priority))

      true ->
        Builder.set_sort_scope(item, SortScope.remote(deprecated?, local_priority))
    end
  end

  defp local_priority(%_{name: name, metadata: metadata}, callback?) do
    cond do
      String.starts_with?(name, "__") -> 9
      callback? -> 8
      # The first argument takes another type than the value in front of the pipe
      Map.has_key?(metadata, :rejects_piped) -> 7
      true -> 1
    end
  end

  defp label(%_{} = callable, env) do
    arg_detail = callable |> argument_names(env) |> Enum.join(", ")

    if callable.parens? do
      "#{callable.name}(#{arg_detail})"
    else
      "#{callable.name} #{arg_detail}"
    end
  end

  defp name_and_arity(%_{name: name, arity: arity}) do
    "#{name}/#{arity}"
  end

  defp sort_text(%_callable{name: name, arity: arity}) do
    normalized_arity =
      arity
      |> Integer.to_string()
      |> String.pad_leading(3, "0")

    # we used to use : as a separator between the name and
    # arity, but this  caused bang functions to sort
    # before non-bang variants, which is incorrect.
    # Using a space sorts correctly, as it's the only ascii
    # character lower than bang

    "#{name} #{normalized_arity}"
  end

  def documentation(%{summary: summary, spec: spec})
      when is_binary(summary) and is_binary(spec) do
    "#{summary}\n```elixir\n#{spec}\n```"
  end

  def documentation(%{summary: summary}) when is_binary(summary) do
    summary
  end

  def documentation(%{spec: spec}) when is_binary(spec) do
    "```elixir\n#{spec}\n```"
  end

  def documentation(_) do
    nil
  end

  defp callback?(%_{name: name, metadata: metadata} = _callable) do
    Map.has_key?(metadata, :implementing) || name === "child_spec"
  end
end
