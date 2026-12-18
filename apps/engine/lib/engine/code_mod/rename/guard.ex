defmodule Engine.CodeMod.Rename.Guard do
  @moduledoc """
  Detects functions whose rename would silently break a contract.

  A function cannot be renamed when other code depends on its exact name even
  though the search index has no references to it:

    * it is marked with `@impl`
    * it is defined inside a `defimpl` block
    * it implements a callback of a behaviour declared (or injected by `use`)
      in the same module
    * it is listed in `defoverridable`
    * it is defined inside a `quote` block, so it is generated into other modules
    * it is injected into the module by `use`
  """
  alias Engine.Analyzer
  alias Engine.Module.Loader
  alias Forge.Ast.Analysis
  alias Forge.Ast.FunctionHead
  alias Forge.Document.Position
  alias Forge.Result
  alias Forge.Search.Indexer.Entry

  @type reason ::
          :impl
          | :defimpl
          | :overridable
          | :quoted
          | :use_injected
          | {:behaviour, module()}

  @type site :: %{analysis: Analysis.t(), entries: [Entry.t()]}

  @type target :: %{
          project: Forge.Project.t(),
          mfa: {module(), atom(), arity()},
          arities: [arity()],
          definitions: [Entry.t()],
          sites: [site()]
        }

  @module_forms [:defmodule, :defimpl, :defprotocol]
  @definitions [:def, :defp, :defmacro, :defmacrop]

  @spec check(target()) ::
          :ok
          | {:error, {:unsupported_rename, {module(), atom(), arity()}, reason()}}
          | {:error, {:stale_reference, Path.t(), Forge.Document.Range.t()}}
  def check(%{mfa: mfa, definitions: definitions, sites: sites} = target) do
    with :ok <- check_use_injected(mfa, definitions) do
      Enum.reduce_while(sites, :ok, fn site, :ok ->
        case check_site(target, site) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp check_use_injected(mfa, definitions) do
    if Enum.any?(definitions, &match?(%Entry{metadata: %{via: :use}}, &1)) do
      {:error, {:unsupported_rename, mfa, :use_injected}}
    else
      :ok
    end
  end

  defp check_site(target, %{analysis: analysis, entries: entries}) do
    all_containers = collect_containers(analysis.ast)

    with {:ok, containers} <- Result.map_ok(entries, &entry_container(all_containers, &1)) do
      containers
      |> Enum.uniq_by(& &1.start)
      |> Enum.find_value(:ok, &container_error(target, analysis, &1))
    end
  end

  defp entry_container(all_containers, %Entry{} = entry) do
    case find_container(all_containers, entry.range.start) do
      {:ok, container} -> {:ok, container}
      :error -> {:error, {:stale_reference, entry.path, entry.range}}
    end
  end

  defp container_error(%{mfa: {module, name, _} = mfa, arities: arities}, analysis, container) do
    case container_reason(container, analysis, module, name, arities) do
      nil -> nil
      reason -> {:error, {:unsupported_rename, mfa, reason}}
    end
  end

  defp container_reason(%{kind: :defimpl}, _analysis, _module, _name, _arities), do: :defimpl

  defp container_reason(%{body: body}, analysis, module, name, arities) do
    items = collect_items(body)
    group = for arity <- arities, do: {name, arity}

    cond do
      quoted?(items, group) -> :quoted
      marked_impl?(items, group) -> :impl
      overridable?(items, analysis, group) -> :overridable
      true -> behaviour_reason(items, analysis, module, group)
    end
  end

  defp quoted?(items, group) do
    Enum.any?(items, fn
      {:definition, definition_group, true} -> overlaps?(definition_group, group)
      _ -> false
    end)
  end

  defp marked_impl?(items, group) do
    items
    |> Enum.reduce({false, []}, fn
      {:impl, impl?}, {_pending, marked} -> {impl?, marked}
      {:definition, definition_group, _}, {true, marked} -> {false, definition_group ++ marked}
      {:definition, _, _}, {false, marked} -> {false, marked}
      _, acc -> acc
    end)
    |> elem(1)
    |> overlaps?(group)
  end

  defp overridable?(items, analysis, group) do
    Enum.any?(items, fn
      {:overridable, arg, position} ->
        overlaps?(overridable_functions(arg, analysis, position), group)

      _ ->
        false
    end)
  end

  defp behaviour_reason(items, analysis, module, group) do
    items
    |> Enum.flat_map(fn
      {:behaviour, arg, position} -> behaviour_module(arg, analysis, position)
      _ -> []
    end)
    |> Enum.concat(compiled_behaviours(module))
    |> Enum.uniq()
    |> Enum.find_value(fn behaviour ->
      if overlaps?(callbacks(behaviour), group), do: {:behaviour, behaviour}
    end)
  end

  defp compiled_behaviours(module) do
    if Loader.ensure_loaded?(module) do
      attributes = module.module_info(:attributes)

      # Erlang allows both spelling variants:
      # https://www.erlang.org/doc/system/modules.html#behaviour-module-attribute
      [:behaviour, :behavior]
      |> Enum.flat_map(&Keyword.get_values(attributes, &1))
      |> List.flatten()
    else
      []
    end
  end

  defp overlaps?(left, right), do: Enum.any?(left, &(&1 in right))

  defp overridable_functions({:__block__, _, [keyword]}, analysis, position)
       when is_list(keyword),
       do: overridable_functions(keyword, analysis, position)

  defp overridable_functions(keyword, _analysis, _position) when is_list(keyword) do
    for {{:__block__, _, [name]}, {:__block__, _, [arity]}} <- keyword,
        is_atom(name) and is_integer(arity),
        do: {name, arity}
  end

  defp overridable_functions({:__aliases__, _, _} = arg, analysis, position) do
    arg
    |> behaviour_module(analysis, position)
    |> Enum.flat_map(&callbacks/1)
  end

  defp overridable_functions(_arg, _analysis, _position), do: []

  defp behaviour_module({:__aliases__, _, segments}, analysis, {line, column}) do
    position = Position.new(analysis.document, line, column)

    case Analyzer.expand_alias(segments, analysis, position) do
      {:ok, module} -> [module]
      :error -> []
    end
  end

  defp behaviour_module({:__block__, _, [module]}, _analysis, _position) when is_atom(module),
    do: [module]

  defp behaviour_module(_arg, _analysis, _position), do: []

  defp callbacks(module) do
    if Loader.ensure_loaded?(module) and function_exported?(module, :behaviour_info, 1) do
      module.behaviour_info(:callbacks)
    else
      []
    end
  end

  defp collect_containers(ast) do
    {_, containers} =
      Macro.prewalk(ast, [], fn
        {kind, meta, args} = node, acc when kind in [:defmodule, :defimpl] and is_list(args) ->
          {node, container(kind, meta, args) ++ acc}

        node, acc ->
          {node, acc}
      end)

    containers
  end

  defp find_container(containers, %Position{line: line, character: character}) do
    containers
    |> Enum.filter(&contains?(&1, {line, character}))
    |> Enum.max_by(& &1.start, fn -> nil end)
    |> case do
      nil -> :error
      container -> {:ok, container}
    end
  end

  defp container(kind, meta, args) do
    with {:ok, line} <- Keyword.fetch(meta, :line),
         {:ok, column} <- Keyword.fetch(meta, :column),
         {:ok, [line: end_line, column: end_column]} <- Keyword.fetch(meta, :end),
         {:ok, body} <- do_block(args) do
      [%{kind: kind, start: {line, column}, finish: {end_line, end_column + 3}, body: body}]
    else
      _ -> []
    end
  end

  defp contains?(%{start: start, finish: finish}, position),
    do: start <= position and position <= finish

  defp do_block(args) do
    args
    |> Enum.filter(&is_list/1)
    |> Enum.flat_map(& &1)
    |> Enum.find_value(:error, fn
      {{:__block__, _, [:do]}, body} -> {:ok, body}
      _ -> nil
    end)
  end

  defp collect_items(body) do
    {_, {_depth, items}} = Macro.traverse(body, {0, []}, &pre/2, &post/2)
    Enum.reverse(items)
  end

  defp pre({:quote, _, _} = node, {depth, items}), do: {node, {depth + 1, items}}

  defp pre({kind, _, args}, acc) when kind in @module_forms and is_list(args),
    do: {:pruned, acc}

  defp pre({:@, _, [{:impl, _, [arg]}]} = node, {depth, items}),
    do: {node, {depth, [{:impl, impl?(arg)} | items]}}

  defp pre({:@, meta, [{:behaviour, _, [arg]}]} = node, {depth, items}),
    do: {node, {depth, [{:behaviour, arg, position(meta)} | items]}}

  defp pre({:defoverridable, meta, [arg]} = node, {depth, items}),
    do: {node, {depth, [{:overridable, arg, position(meta)} | items]}}

  defp pre({kind, _, [head | _]} = node, {depth, items}) when kind in @definitions do
    {node, {depth, definition_item(head, depth, items)}}
  end

  defp pre({:defdelegate, _, [call | _]} = node, {depth, items}) do
    {node, {depth, definition_item(call, depth, items)}}
  end

  defp pre(node, acc), do: {node, acc}

  defp post({:quote, _, _} = node, {depth, items}), do: {node, {depth - 1, items}}
  defp post(node, acc), do: {node, acc}

  defp impl?({:__block__, _, [false]}), do: false
  defp impl?(_arg), do: true

  defp definition_item(head, depth, items) do
    case head_functions(head) do
      [] -> items
      group -> [{:definition, group, depth > 0} | items]
    end
  end

  defp head_functions(head) do
    case FunctionHead.parse(head) do
      {:ok, name, arities} -> for arity <- arities, do: {name, arity}
      :error -> []
    end
  end

  defp position(meta) do
    {Keyword.fetch!(meta, :line), Keyword.fetch!(meta, :column)}
  end
end
