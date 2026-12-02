defmodule Engine.CodeMod.Rename.NameLocator do
  @moduledoc """
  Locates the exact range of a function name token in the current contents of a
  document.

  The search index records where a call, capture or definition starts, but not
  where the function name itself is. The locator parses the document, collects
  every AST node that could hold the name and resolves an index entry's range
  to the range of the name token.
  """
  alias Forge.Ast
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range

  defstruct [:document, :name, :candidates]

  @type position :: {line :: pos_integer(), character :: pos_integer()}
  @type t :: %__MODULE__{
          document: Document.t(),
          name: String.t(),
          candidates: %{position() => [position()]}
        }

  @spec new(Document.t(), atom()) :: {:ok, t()} | :error
  def new(%Document{} = document, fun_name) when is_atom(fun_name) do
    case Ast.from(document) do
      {:ok, ast, _comments} ->
        {_ast, candidates} =
          Macro.prewalk(ast, [], fn node, acc -> {node, collect(node, fun_name) ++ acc} end)

        candidates = Enum.group_by(candidates, &elem(&1, 0), &elem(&1, 1))

        {:ok,
         %__MODULE__{
           document: document,
           name: Atom.to_string(fun_name),
           candidates: candidates
         }}

      _ ->
        :error
    end
  end

  @spec locate(t(), Range.t()) :: {:ok, Range.t()} | :error
  def locate(%__MODULE__{} = locator, %Range{start: %Position{line: line, character: character}}) do
    %__MODULE__{document: document, name: name, candidates: candidates} = locator
    name_length = String.length(name)

    candidates
    |> Map.get({line, character}, [])
    |> Enum.find_value(:error, fn {name_line, name_character} ->
      range =
        Range.new(
          Position.new(document, name_line, name_character),
          Position.new(document, name_line, name_character + name_length)
        )

      if Document.fragment(document, range.start, range.end) == name do
        {:ok, range}
      end
    end)
  end

  defp collect(node, fun_name) do
    local_call(node, fun_name) ++ remote_call(node, fun_name) ++ dynamic_call(node, fun_name)
  end

  defp local_call({name, meta, args}, name) when is_list(args) or is_nil(args) do
    case position(meta) do
      nil -> []
      position -> [{position, position}]
    end
  end

  defp local_call(_node, _fun_name), do: []

  defp remote_call({{:., _, [{:__aliases__, alias_meta, _}, name]}, meta, _args}, name) do
    case {position(alias_meta), position(meta)} do
      {start, name_position} when not is_nil(start) and not is_nil(name_position) ->
        [{start, name_position}]

      _ ->
        []
    end
  end

  defp remote_call(_node, _fun_name), do: []

  defp dynamic_call({:apply, meta, [{:__aliases__, _, _}, {:__block__, atom_meta, [name]}, _]}, name) do
    atom_candidate(position(meta), position(atom_meta))
  end

  defp dynamic_call(
         {{:., _, [{:__aliases__, alias_meta, [:Kernel]}, :apply]}, _,
          [{:__aliases__, _, _}, {:__block__, atom_meta, [name]}, _]},
         name
       ) do
    atom_candidate(position(alias_meta), position(atom_meta))
  end

  defp dynamic_call(_node, _fun_name), do: []

  defp atom_candidate({_, _} = start, {atom_line, atom_character}) do
    [{start, {atom_line, atom_character + 1}}]
  end

  defp atom_candidate(_start, _atom_position), do: []

  defp position(meta) when is_list(meta) do
    with {:ok, line} <- Keyword.fetch(meta, :line),
         {:ok, column} <- Keyword.fetch(meta, :column) do
      {line, column}
    else
      :error -> nil
    end
  end
end
