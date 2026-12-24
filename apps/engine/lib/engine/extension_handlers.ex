defmodule Engine.ExtensionHandlers do
  @moduledoc false

  def run({module, function}, request),
    do: apply(String.to_atom(module), String.to_atom(function), [request_atoms(request)])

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
end
