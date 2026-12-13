defmodule Engine.ExtensionHandlers do
  @moduledoc false

  def run({module, function}, request), do: apply(module, function, [import_atoms(request)])

  # Expert sends the names of imports as strings, so we turn them into the atoms
  # that handlers read.
  defp import_atoms(%{imports: imports} = request) do
    imports = for {module, name, arity} <- imports, do: {module, String.to_atom(name), arity}
    %{request | imports: imports}
  end

  defp import_atoms(request), do: request
end
