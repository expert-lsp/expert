defmodule Engine.CodeMod.Rename.NameLocator do
  @moduledoc """
  Locates the exact range of a function name token in the current contents of a
  document.

  The search index records where a call, capture, definition or other mention
  starts, but not where the function name itself is. The locator parses the
  document, collects every AST node that could hold the name and resolves an
  index entry's range to the edits a rename needs there.

  A location is either the range of a name token to replace, or the position at
  which an `as:` option has to be inserted into a `defdelegate`.
  """
  alias Forge.Ast
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range

  defstruct [:document, :name, :candidates]

  @type position :: {line :: pos_integer(), character :: pos_integer()}
  @type candidate ::
          {:name, position()}
          | {:name_and_insert, position(), position()}
          | {:insert_as, :new, position()}
  @type location ::
          {:name, Range.t()}
          | {:insert_as, :old | :new, Range.t()}
  @type t :: %__MODULE__{
          document: Document.t(),
          name: String.t(),
          candidates: %{position() => [candidate()]}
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

  @spec locate(t(), Range.t()) :: {:ok, [location()]} | :error
  def locate(%__MODULE__{} = locator, %Range{start: %Position{line: line, character: character}}) do
    locations =
      locator.candidates
      |> Map.get({line, character}, [])
      |> Enum.flat_map(&locations(locator, &1))
      |> Enum.uniq()

    case locations do
      [] -> :error
      locations -> {:ok, locations}
    end
  end

  defp locations(locator, {:name, name_position}) do
    case name_range(locator, name_position) do
      {:ok, range} -> [{:name, range}]
      :error -> []
    end
  end

  defp locations(locator, {:name_and_insert, name_position, insert_position}) do
    case name_range(locator, name_position) do
      {:ok, range} -> [{:name, range}, {:insert_as, :old, insert_range(locator, insert_position)}]
      :error -> []
    end
  end

  defp locations(locator, {:insert_as, which, insert_position}) do
    [{:insert_as, which, insert_range(locator, insert_position)}]
  end

  defp name_range(%__MODULE__{document: document, name: name}, {line, character}) do
    range =
      Range.new(
        Position.new(document, line, character),
        Position.new(document, line, character + String.length(name))
      )

    if Document.fragment(document, range.start, range.end) == name do
      {:ok, range}
    else
      :error
    end
  end

  defp insert_range(%__MODULE__{document: document}, {line, character}) do
    position = Position.new(document, line, character)
    Range.new(position, position)
  end

  defp collect(node, fun_name) do
    local_call(node, fun_name) ++
      remote_call(node, fun_name) ++
      dynamic_call(node, fun_name) ++
      keyword_key(node, fun_name) ++
      defdelegate_call(node, fun_name)
  end

  defp local_call({name, meta, args}, name) when is_list(args) or is_nil(args) do
    case position(meta) do
      nil -> []
      position -> [{position, {:name, position}}]
    end
  end

  defp local_call(_node, _fun_name), do: []

  defp remote_call({{:., _, [{:__aliases__, alias_meta, _}, name]}, meta, _args}, name) do
    remote_candidate(position(alias_meta), position(meta))
  end

  defp remote_call({{:., _, [{:__MODULE__, module_meta, nil}, name]}, meta, _args}, name) do
    remote_candidate(position(module_meta), position(meta))
  end

  defp remote_call(_node, _fun_name), do: []

  defp remote_candidate({_, _} = start, {_, _} = name_position),
    do: [{start, {:name, name_position}}]

  defp remote_candidate(_start, _name_position), do: []

  defp dynamic_call(
         {:apply, meta, [{:__aliases__, _, _}, {:__block__, atom_meta, [name]}, _]},
         name
       ) do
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
    [{start, {:name, {atom_line, atom_character + 1}}}]
  end

  defp atom_candidate(_start, _atom_position), do: []

  defp keyword_key({:__block__, meta, [name]}, name) do
    case {Keyword.get(meta, :format), position(meta)} do
      {:keyword, {_, _} = position} -> [{position, {:name, position}}]
      _ -> []
    end
  end

  defp keyword_key(_node, _fun_name), do: []

  defp defdelegate_call({:defdelegate, meta, [call, [_ | _] = options]}, fun_name) do
    with {head_name, _args} <- Macro.decompose_call(call),
         {:ok, pairs} <- delegate_pairs(options),
         {_, _} = delegate_start <- position(meta),
         {_, _} = head_start <- position(elem(call, 1)) do
      case Keyword.fetch(pairs, :as) do
        {:ok, {:__block__, as_meta, [^fun_name]}} ->
          atom_candidate(delegate_start, position(as_meta))

        :error when head_name == fun_name ->
          insert_position = end_position(pairs)

          [
            {delegate_start, {:insert_as, :new, insert_position}},
            {head_start, {:name_and_insert, head_start, insert_position}}
          ]

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp defdelegate_call(_node, _fun_name), do: []

  defp delegate_pairs(options) do
    pairs =
      for option <- options do
        case option do
          {{:__block__, _, [key]}, value} when is_atom(key) -> {key, value}
          _ -> :error
        end
      end

    if :error in pairs, do: :error, else: {:ok, pairs}
  end

  defp end_position(pairs) do
    {_key, last_value} = List.last(pairs)
    %{end: [line: line, column: column]} = Sourceror.get_range(last_value)
    {line, column}
  end

  defp position(meta) when is_list(meta) do
    with {:ok, line} <- Keyword.fetch(meta, :line),
         {:ok, column} <- Keyword.fetch(meta, :column) do
      {line, column}
    else
      :error -> nil
    end
  end
end
