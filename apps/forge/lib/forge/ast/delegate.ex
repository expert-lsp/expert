defmodule Forge.Ast.Delegate do
  @moduledoc """
  Interprets a `defdelegate` call parsed with literals encoded as `__block__` nodes.

  `defdelegate foo(a, b \\\\ 1), to: Other, as: :bar` is parsed into the defined name
  and arities, and its options.
  """
  alias Forge.Ast.FunctionHead
  alias Forge.Result

  defstruct [:call, :name, :arities, :options]

  @type t :: %__MODULE__{
          call: Macro.t(),
          name: atom(),
          arities: Range.t(),
          options: [{atom(), Macro.t()}]
        }

  @spec parse(Macro.t()) :: {:ok, t()} | :error
  def parse({:defdelegate, _, [call, options]}) do
    with {:ok, name, arities} <- FunctionHead.parse(call),
         {:ok, [_ | _] = options} <- parse_options(options) do
      {:ok, %__MODULE__{call: call, name: name, arities: arities, options: options}}
    else
      _ -> :error
    end
  end

  def parse(_ast), do: :error

  @doc """
  Returns the AST of the option with the given key.
  """
  @spec fetch_option(t(), atom()) :: {:ok, Macro.t()} | :error
  def fetch_option(%__MODULE__{options: options}, key), do: Keyword.fetch(options, key)

  @doc """
  Returns the segments of the delegated module when it is given as an alias.
  """
  @spec fetch_target_segments(t()) :: {:ok, [atom()]} | :error
  def fetch_target_segments(%__MODULE__{} = delegate) do
    case fetch_option(delegate, :to) do
      {:ok, {:__aliases__, _, segments}} -> {:ok, segments}
      _ -> :error
    end
  end

  @doc """
  Returns the name of the function in the delegated module.
  """
  @spec target_name(t()) :: atom()
  def target_name(%__MODULE__{name: name} = delegate) do
    case fetch_option(delegate, :as) do
      {:ok, {:__block__, _, [as]}} when is_atom(as) -> as
      _ -> name
    end
  end

  defp parse_options({:__block__, _, [options]}) when is_list(options), do: parse_options(options)

  defp parse_options(options) when is_list(options) do
    Result.map_ok(options, fn
      {{:__block__, _, [key]}, value} when is_atom(key) -> {:ok, {key, value}}
      _other -> {:error, :malformed_option}
    end)
  end

  defp parse_options(_options), do: :error
end
