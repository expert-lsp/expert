defmodule Forge.Result do
  @moduledoc """
  Helpers for working with `{:ok, value} | {:error, reason}` results.
  """

  @doc """
  Maps `enumerable` with `fun`, stopping at the first error.

  `fun` must return `{:ok, value}` or `{:error, reason}`. Returns `{:ok, values}` with the
  mapped values in their original order, or the first `{:error, reason}` tuple returned by
  `fun`, unchanged. Elements after the first error are not visited.

  ## Examples

      iex> Forge.Result.map_ok([1, 2, 3], &{:ok, &1 * 2})
      {:ok, [2, 4, 6]}

      iex> Forge.Result.map_ok([1, 2, 3], fn
      ...>   2 -> {:error, :two}
      ...>   n -> {:ok, n}
      ...> end)
      {:error, :two}
  """
  @spec map_ok(Enumerable.t(), (term() -> {:ok, value} | {:error, reason})) ::
          {:ok, [value]} | {:error, reason}
        when value: term(), reason: term()
  def map_ok(enumerable, fun) when is_function(fun, 1) do
    enumerable
    |> Enum.reduce_while({:ok, []}, fn element, {:ok, acc} ->
      case fun.(element) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _} = error -> error
    end
  end
end
