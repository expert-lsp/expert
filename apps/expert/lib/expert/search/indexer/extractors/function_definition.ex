defmodule Expert.Search.Indexer.Extractors.FunctionDefinition do
  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.Source.Reducer
  alias Expert.Search.Subject
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Delegate
  alias Forge.Ast.FunctionHead
  alias Forge.Search.Indexer.Entry

  @function_definitions [:def, :defp, :defmacro, :defmacrop]

  def extract({definition, _, [{fn_name, _, _} = def_ast | body]} = ast, %Reducer{} = reducer)
      when is_atom(fn_name) and definition in @function_definitions do
    with {:ok, detail_range} <- Ast.Range.fetch(def_ast, reducer.analysis.document),
         true <- valid_bodyless_head?(body, reducer.analysis, detail_range),
         {:ok, module} <- Analyzer.current_module(reducer.analysis, detail_range.start),
         {:ok, fun_name, arities} <- FunctionHead.parse(def_ast) do
      block_r = block_range(reducer.analysis, ast)
      fun_type = type(definition)
      app = Reducer.application(reducer, module)

      {args, args_and_guards} =
        case def_ast do
          {:when, _, [{_, _, args} | guards]} -> {args, [args | guards]}
          {_, _, args} -> {args, args}
        end

      entries =
        for a <- arities do
          reducer.analysis.document.path
          |> Entry.block_definition(
            Reducer.current_block(reducer),
            Subject.mfa(module, fun_name, a),
            fun_type,
            block_r,
            detail_range,
            app
          )
          |> Entry.put_metadata(%{arguments: Ast.parameter_names(args || [], a)})
        end

      {:ok, entries, [args_and_guards, body]}
    else
      _ ->
        :ignored
    end
  end

  def extract({:defdelegate, _, [{_, _, args} = call, _]} = node, %Reducer{} = reducer) do
    document = reducer.analysis.document

    with {:ok, detail_range} <- Ast.Range.fetch(call, document),
         {:ok, module} <- Analyzer.current_module(reducer.analysis, detail_range.start),
         {:ok, delegate} <- Delegate.parse(node),
         {:ok, {delegated_module, delegated_name, arity}} <-
           fetch_delegated_mfa(delegate, reducer.analysis, detail_range.start) do
      metadata = %{
        original_arity: arity,
        original_function: delegated_name,
        original_mfa: Subject.mfa(delegated_module, delegated_name, arity),
        original_module: delegated_module
      }

      entries =
        for a <- delegate.arities do
          document.path
          |> Entry.definition(
            Reducer.current_block(reducer),
            Subject.mfa(module, delegate.name, a),
            {:function, :delegate},
            detail_range,
            Reducer.application(reducer, module)
          )
          |> Entry.put_metadata(Map.put(metadata, :arguments, Ast.parameter_names(args || [], a)))
        end

      {:ok, entries}
    else
      _ ->
        :ignored
    end
  end

  def extract(_ast, _reducer) do
    :ignored
  end

  def fetch_delegated_mfa(%Delegate{} = delegate, analysis, position) do
    with {:ok, segments} <- Delegate.fetch_target_segments(delegate),
         {:ok, module} <- Analyzer.expand_alias(segments, analysis, position) do
      {:ok, {module, Delegate.target_name(delegate), delegate.arities.last}}
    else
      _ ->
        :error
    end
  end

  defp valid_bodyless_head?([], %Analysis{valid?: false, document: document}, range) do
    # Partial AST can make `def run(arg do ... end` look like a bodyless declaration.
    source = Forge.Document.fragment(document, range.start, range.end)
    match?({:ok, _}, Code.string_to_quoted(source))
  end

  defp valid_bodyless_head?(_body, _analysis, _range), do: true

  defp type(:def), do: {:function, :public}
  defp type(:defp), do: {:function, :private}
  defp type(:defmacro), do: {:macro, :public}
  defp type(:defmacrop), do: {:macro, :private}

  defp block_range(%Analysis{} = analysis, def_ast) do
    case Ast.Range.fetch(def_ast, analysis.document) do
      {:ok, range} -> range
      _ -> nil
    end
  end
end
