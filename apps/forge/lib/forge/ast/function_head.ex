defmodule Forge.Ast.FunctionHead do
  @moduledoc """
  Interprets the head of a function definition or `defdelegate` call.

  A head such as `foo(a, b \\\\ 1)` defines every arity from the number of
  arguments without defaults up to the total number of arguments.
  """

  @doc """
  Returns the function name and the range of arities a head defines.

  Accepts a bare head (`foo(a, b)`), a head with a guard (`foo(a) when is_atom(a)`)
  and a bodyless head with no parentheses (`foo`).
  """
  @spec parse(Macro.t()) :: {:ok, atom(), Range.t()} | :error
  def parse({:when, _, [head | _]}), do: parse(head)

  def parse({name, _, args}) when is_atom(name) and (is_list(args) or is_nil(args)) do
    args = args || []
    max = length(args)
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))

    {:ok, name, (max - defaults)..max//1}
  end

  def parse(_head), do: :error
end
