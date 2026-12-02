defmodule Expert.Search.Indexer.Extractors.FunctionSpec do
  @moduledoc """
  Extracts references to function names from the heads of `@spec` attributes.

  The references use the `{:function, :spec}` type so they never count as calls.
  """

  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.Source.Reducer
  alias Expert.Search.Subject
  alias Forge.Ast
  alias Forge.Search.Indexer.Entry

  def extract({:@, _, [{:spec, _, [spec]}]}, %Reducer{} = reducer) do
    with {:ok, {name, _, args} = head} when is_atom(name) <- fetch_head(spec),
         {:ok, range} <- Ast.Range.fetch(head, reducer.analysis.document),
         {:ok, module} <- Analyzer.current_module(reducer.analysis, range.start) do
      entry =
        Entry.reference(
          reducer.analysis.document.path,
          Reducer.current_block(reducer),
          Subject.mfa(module, name, arity(args)),
          {:function, :spec},
          range,
          Reducer.application(reducer, module)
        )

      {:ok, entry}
    else
      _ -> :ignored
    end
  end

  def extract(_ast, _reducer) do
    :ignored
  end

  defp fetch_head({:when, _, [spec | _guards]}), do: fetch_head(spec)
  defp fetch_head({:"::", _, [head, _return]}), do: {:ok, head}
  defp fetch_head(_spec), do: :error

  defp arity(nil), do: 0
  defp arity(args) when is_list(args), do: length(args)
end
