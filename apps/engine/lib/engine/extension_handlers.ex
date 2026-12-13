defmodule Engine.ExtensionHandlers do
  @moduledoc false

  @timeout 10_000

  def call_all(handlers, request, timeout \\ @timeout) do
    request = import_atoms(request)
    for {module, function} <- handlers, do: call(module, function, request, timeout)
  end

  # Expert sends the names of imports as strings, so we turn them into the atoms
  # that handlers read.
  defp import_atoms(%{imports: imports} = request) do
    imports = for {module, name, arity} <- imports, do: {module, String.to_atom(name), arity}
    %{request | imports: imports}
  end

  defp import_atoms(request), do: request

  defp call(module, function, request, timeout) do
    task = Task.Supervisor.async_nolink(__MODULE__.Supervisor, module, function, [request])

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {:ok, result}
      {:exit, reason} -> {:error, Exception.format_exit(reason)}
      nil -> {:error, "timed out after #{timeout} ms"}
    end
  end
end
