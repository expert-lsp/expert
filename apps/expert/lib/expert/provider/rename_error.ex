defmodule Expert.Provider.RenameError do
  @moduledoc """
  Turns rename errors returned by the engine into messages for the user.
  """

  @spec message(
          {:name_conflict, {module(), atom(), arity()}, term()}
          | {:unsupported_rename, {module(), atom(), arity()}, term()}
          | {:stale_reference, Path.t(), Forge.Document.Range.t()}
        ) :: String.t()
  def message({:stale_reference, path, %Forge.Document.Range{} = range}) do
    "Cannot rename: the code at #{path}:#{range.start.line} " <>
      "no longer matches the search index. Save all files, wait for the project to " <>
      "recompile and re-index, then try again."
  end

  def message({:name_conflict, {module, name, arity}, :already_defined}) do
    "Cannot rename to `#{name}/#{arity}`: #{inspect(module)} already defines `#{name}/#{arity}`"
  end

  def message({:name_conflict, {module, name, arity}, {:imported, imported_module}}) do
    "Cannot rename to `#{name}/#{arity}`: conflicts with " <>
      "#{inspect(imported_module)}.#{name}/#{arity} imported into #{inspect(module)}"
  end

  def message({:unsupported_rename, {module, name, arity}, reason}) do
    "Cannot rename `#{name}/#{arity}`: #{unsupported_reason(module, reason)}"
  end

  defp unsupported_reason(_module, :impl), do: "it implements a behaviour callback (@impl)"

  defp unsupported_reason(_module, :defimpl),
    do: "it is defined inside a protocol implementation (defimpl)"

  defp unsupported_reason(_module, {:behaviour, behaviour}),
    do: "it implements a callback of the #{inspect(behaviour)} behaviour"

  defp unsupported_reason(_module, :overridable),
    do: "it is marked as overridable (defoverridable)"

  defp unsupported_reason(_module, :quoted),
    do: "it is defined inside a quote block and generated into other modules"

  defp unsupported_reason(module, :use_injected),
    do: "it is injected into #{inspect(module)} by `use`"
end
