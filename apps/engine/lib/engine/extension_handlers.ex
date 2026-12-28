defmodule Engine.ExtensionHandlers do
  @moduledoc false

  def run({module, function}, request),
    do: apply(String.to_atom(module), String.to_atom(function), [request_atoms(request)])

  # Expert sends names as strings, so we turn them into the atoms that handlers read.
  defp request_atoms(
         %{aliases: aliases, imports: imports, call: call, semantic: semantic} = request
       ) do
    target = target_atoms(semantic.target)

    %{
      environments(request)
      | aliases: aliases(aliases),
        imports: imports(imports),
        call: %{call | target: target},
        semantic: %{semantic | scope: scope_atom(semantic.scope), target: target}
    }
  end

  defp request_atoms(%{files: files} = request) do
    files =
      for file <- files do
        file
        |> environments()
        |> Map.replace_lazy(:calls, &calls/1)
        |> Map.replace_lazy(:sigils, fn sigils ->
          Enum.map(sigils, &Map.update!(&1, :environment, fn env -> environment(env) end))
        end)
      end

    %{request | files: files}
  end

  defp request_atoms(request), do: request

  defp calls(calls), do: for(call <- calls, do: %{call | target: target_atoms(call.target)})

  defp environments(map),
    do: Map.replace_lazy(map, :environments, fn envs -> Enum.map(envs, &environment/1) end)

  # Only the environments the tracer records have a function.
  defp environment(env) do
    env
    |> Map.replace_lazy(:function, fn
      {name, arity} -> {atom(name), arity}
      nil -> nil
    end)
    |> Map.merge(%{
      module: atom(env.module),
      imports: imports(env.imports),
      aliases: aliases(env.aliases)
    })
  end

  defp aliases(aliases),
    do: Map.new(aliases, fn {as, module} -> {Enum.map(as, &atom/1), atom(module)} end)

  defp imports(imports),
    do: for({module, name, arity} <- imports, do: {atom(module), atom(name), arity})

  defp atom(name) when is_binary(name), do: String.to_atom(name)
  defp atom(name), do: name

  defp target_atoms(nil), do: nil

  defp target_atoms({module, name, arity}),
    do: {String.to_atom(module), String.to_atom(name), arity}

  defp scope_atom({:atom, name}), do: String.to_atom(name)
  defp scope_atom(scope), do: scope
end
