defmodule Expert.Search.Indexer.Extractors.FunctionImport do
  @moduledoc """
  Extracts references to function names from the `only:` and `except:` lists of `import`.

  The references use the `{:function, :import}` type so they never count as calls.
  """

  alias Expert.Search.Indexer.Analyzer
  alias Expert.Search.Indexer.Source.Reducer
  alias Expert.Search.Subject
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Search.Indexer.Entry

  def extract(
        {:import, _, [{:__aliases__, _, segments}, [_ | _] = options]},
        %Reducer{} = reducer
      ) do
    document = reducer.analysis.document

    with {:ok, module} <-
           Analyzer.expand_alias(segments, reducer.analysis, Reducer.position(reducer)),
         [_ | _] = names <- imported_names(options) do
      block = Reducer.current_block(reducer)
      application = Reducer.application(reducer, module)

      entries =
        for {name, arity, line, column} <- names do
          name_length = name |> Atom.to_string() |> String.length()

          range =
            Range.new(
              Position.new(document, line, column),
              Position.new(document, line, column + name_length)
            )

          Entry.reference(
            document.path,
            block,
            Subject.mfa(module, name, arity),
            {:function, :import},
            range,
            application
          )
        end

      {:ok, entries}
    else
      _ -> :ignored
    end
  end

  def extract(_ast, _reducer) do
    :ignored
  end

  defp imported_names(options) do
    for {{:__block__, _, [option]}, {:__block__, _, [list]}} <- options,
        option in [:only, :except] and is_list(list),
        {{:__block__, meta, [name]}, {:__block__, _, [arity]}} <- list,
        is_atom(name) and is_integer(arity),
        {:ok, line} <- [Keyword.fetch(meta, :line)],
        {:ok, column} <- [Keyword.fetch(meta, :column)] do
      {name, arity, line, column}
    end
  end
end
