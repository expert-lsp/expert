defmodule Engine.ExtensionHandlers do
  @moduledoc false

  @timeout 10_000

  def call_all(handlers, request, timeout \\ @timeout) do
    request = request_atoms(request)

    for {module, function} <- handlers,
        do: call(String.to_atom(module), String.to_atom(function), request, timeout)
  end

  # Expert sends names as strings, so we turn them into the atoms that handlers read.
  defp request_atoms(%{imports: imports, call: call, semantic: semantic} = request) do
    target = target_atoms(semantic.target)

    %{
      request
      | imports: for({module, name, arity} <- imports, do: {module, String.to_atom(name), arity}),
        call: %{call | target: target},
        semantic: %{semantic | scope: scope_atom(semantic.scope), target: target}
    }
  end

  defp request_atoms(%{files: files} = request) do
    files =
      for file <- files do
        calls = for call <- file.calls, do: %{call | target: target_atoms(call.target)}
        %{file | calls: calls}
      end

    %{request | files: files}
  end

  defp request_atoms(request), do: request

  defp target_atoms(nil), do: nil

  defp target_atoms({module, name, arity}),
    do: {String.to_atom(module), String.to_atom(name), arity}

  defp scope_atom({:atom, name}), do: String.to_atom(name)
  defp scope_atom(scope), do: scope

  defp call(module, function, request, timeout) do
    task = Task.Supervisor.async_nolink(__MODULE__.Supervisor, module, function, [request])

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {:ok, result}
      {:exit, reason} -> {:error, Exception.format_exit(reason)}
      nil -> {:error, "timed out after #{timeout} ms"}
    end
  end
end
