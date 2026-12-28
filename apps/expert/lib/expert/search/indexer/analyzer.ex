defmodule Expert.Search.Indexer.Analyzer do
  alias Expert.Search.Indexer.Analysis.Aliases
  alias Expert.Search.Indexer.Analysis.Imports
  alias Expert.Search.Indexer.Analysis.Requires
  alias Expert.Search.Indexer.Analysis.Uses
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Analysis.Require
  alias Forge.Ast.Analysis.Use
  alias Forge.Document.Position

  require Logger

  defdelegate imports_at(analysis, position), to: Imports, as: :at
  defdelegate import_module_for(analysis, position, fun, arity), to: Imports, as: :module_for

  def imports_at(%Analysis{} = analysis, %Position{} = position, module_exports)
      when is_function(module_exports, 1) do
    Imports.at(analysis, position, module_exports)
  end

  @spec requires_at(Analysis.t(), Position.t()) :: [module()]
  def requires_at(%Analysis{} = analysis, %Position{} = position) do
    analysis
    |> Requires.at(position)
    |> Enum.reduce([], fn %Require{} = require, acc ->
      case expand_alias(require.module, analysis, position) do
        {:ok, expanded} -> [expanded | acc]
        _ -> [Module.concat(require.as) | acc]
      end
    end)
  end

  @spec uses_at(Analysis.t(), Position.t()) :: [module()]
  def uses_at(%Analysis{} = analysis, %Position{} = position) do
    analysis
    |> Uses.at(position)
    |> Enum.reduce([], fn %Use{} = use, acc ->
      case expand_alias(use.module, analysis, position) do
        {:ok, expanded} -> [expanded | acc]
        _ -> [Module.concat(use.module) | acc]
      end
    end)
  end

  def resolve_local_call(%Analysis{} = analysis, %Position{} = position, function_name, arity) do
    case import_module_for(analysis, position, function_name, arity) do
      {:ok, module} ->
        {module, function_name, arity}

      :error ->
        {current_module_at(analysis, position), function_name, arity}
    end
  end

  def resolve_local_call(
        %Analysis{} = analysis,
        %Position{} = position,
        function_name,
        arity,
        module_exports
      )
      when is_function(module_exports, 1) do
    case Imports.module_for(analysis, position, function_name, arity, module_exports) do
      {:ok, module} ->
        {module, function_name, arity}

      :error ->
        {current_module_at(analysis, position), function_name, arity}
    end
  end

  defp current_module_at(analysis, position) do
    case Aliases.fetch(Aliases.in_scope(analysis, position), [:__MODULE__]) do
      {:ok, module} -> module
      :error -> nil
    end
  end

  @doc """
  Expands an alias at the given position in the context of a document
  analysis.

  When we refer to a module, it's usually a short name, often aliased or
  in a nested module. This function finds the full name of the module at
  a cursor position.

  For example, if we have:

      defmodule Project do
        defmodule Issue do
          defstruct [:message]
        end

        def message(%Issue{|} = issue) do # cursor marked as `|`
        end
      end

  We could get the expansion for the `Issue` alias at the cursor position
  like so:

      iex> Analyzer.expand_alias([:Issue], analysis, position)
      {:ok, Project.Issue}

  Another example:

      defmodule Project do
        defmodule Issue do
          defstruct [:message]
        end
      end

      defmodule MyModule do
        alias Project, as: MyProject

        def message(%MyProject.Issue{|} = issue) do
        end
      end

  This would yield the same result:

      iex> Analyzer.expand_alias([:MyProject, :Issue], analysis, position)
      {:ok, Project.Issue}

  If no aliases are present at the given position, no expansion occurs:

      iex> Analyzer.expand_alias([:Some, :Other, :Module], analysis, position)
      {:ok, Some.Other.Module}

  """
  @spec expand_alias(
          Ast.alias_segments() | module(),
          Analysis.t(),
          Position.t() | {Position.line(), Position.character()}
        ) ::
          {:ok, module()} | :error
  def expand_alias([_ | _] = segments, %Analysis{} = analysis, %Position{} = position) do
    with %Analysis{valid?: true} = analysis <- Forge.Ast.reanalyze_to(analysis, position),
         aliases = Aliases.in_scope(analysis, position),
         {:ok, resolved} <- resolve_alias(segments, aliases) do
      {:ok, Module.concat(resolved)}
    else
      _ ->
        case segments do
          [:__MODULE__] ->
            # we've had a request for the current module, but none was found
            # so we've failed. This can happen if we're resolving the current
            # module in a script, or inside the defmodule call.
            :error

          _ ->
            if Enum.all?(segments, &is_atom/1) do
              {:ok, Module.concat(segments)}
            else
              :error
            end
        end
    end
  end

  def expand_alias(module, %Analysis{} = analysis, %Position{} = position)
      when is_atom(module) and not is_nil(module) do
    {:elixir, segments} = Ast.Module.safe_split(module, as: :atoms)
    expand_alias(segments, analysis, position)
  end

  def expand_alias(empty, _, _) when empty in [nil, []] do
    Logger.warning("nothing to expand (expand_alias was passed #{inspect(empty)})")
    :error
  end

  @doc """
  Returns the current module at the given position in the analysis
  """
  def current_module(%Analysis{} = analysis, %Position{} = position) do
    expand_alias([:__MODULE__], analysis, position)
  end

  @doc """
  Returns the module that a quoted alias, `__MODULE__` or atom names at the given position
  """
  @spec expand_module(Macro.t(), Analysis.t(), Position.t()) :: {:ok, module()} | :error
  def expand_module({:__aliases__, _, segments}, %Analysis{} = analysis, %Position{} = position),
    do: expand_alias(segments, analysis, position)

  def expand_module({:__block__, _, [value]}, %Analysis{} = analysis, %Position{} = position),
    do: expand_module(value, analysis, position)

  def expand_module({:__MODULE__, _, _}, %Analysis{} = analysis, %Position{} = position),
    do: current_module(analysis, position)

  def expand_module(module, %Analysis{}, %Position{}) when is_atom(module), do: {:ok, module}
  def expand_module(_quoted, %Analysis{}, %Position{}), do: :error

  defp resolve_alias([{:@, _, [{:protocol, _, _}]} | rest], aliases) do
    with {:ok, protocol} <- Aliases.fetch(aliases, [:"@protocol"]) do
      Ast.reify_alias(protocol, rest)
    end
  end

  defp resolve_alias(
         [{:__aliases__, _, [{:@, _, [{:protocol, _, _}]} | _] = protocol}],
         aliases
       ) do
    resolve_alias(protocol, aliases)
  end

  defp resolve_alias([{:@, _, [{:for, _, _} | _]} | rest], aliases) do
    with {:ok, protocol_for} <- Aliases.fetch(aliases, [:"@for"]) do
      Ast.reify_alias(protocol_for, rest)
    end
  end

  defp resolve_alias(
         [{:__aliases__, _, [{:@, _, [{:for, _, _}]} | _] = protocol_for}],
         aliases
       ) do
    resolve_alias(protocol_for, aliases)
  end

  defp resolve_alias([first | _] = segments, aliases) when is_tuple(first) do
    with {:ok, current_module} <- Aliases.fetch(aliases, [:__MODULE__]) do
      Ast.reify_alias(current_module, segments)
    end
  end

  defp resolve_alias([first | _] = segments, aliases) when is_atom(first) do
    with :error <- fetch_leading_alias(segments, aliases) do
      fetch_trailing_alias(segments, aliases)
    end
  end

  defp resolve_alias(_, _), do: :error

  defp fetch_leading_alias([first | rest], aliases) do
    with {:ok, resolved} <- Aliases.fetch(aliases, [first]) do
      {:ok, [resolved | rest]}
    end
  end

  defp fetch_trailing_alias(segments, aliases) do
    # Trailing aliases happen when you use the curly syntax to define multiple aliases
    # in one go, like Foo.{First, Second.Third, Fourth}
    # Our alias mapping will have Third mapped to Foo.Second.Third, so we need to look
    # for Third, whereas the leading alias will look for Second in the mappings.
    # The resolved module must end with all the segments being resolved; otherwise an
    # unrelated alias sharing the last segment (e.g. alias A.B.User while resolving
    # Foo.User) would shadow the literal module.
    with {:ok, resolved} <- Aliases.fetch(aliases, [List.last(segments)]),
         true <- ends_with_segments?(resolved, segments) do
      {:ok, List.wrap(resolved)}
    else
      _ ->
        :error
    end
  end

  defp ends_with_segments?(resolved, segments) when is_atom(resolved) do
    case Ast.Module.safe_split(resolved, as: :atoms) do
      {:elixir, resolved_segments} ->
        resolved_segments
        |> Enum.reverse()
        |> List.starts_with?(Enum.reverse(segments))

      _ ->
        false
    end
  end
end
