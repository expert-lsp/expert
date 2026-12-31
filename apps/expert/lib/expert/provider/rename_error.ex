defmodule Expert.Provider.RenameError do
  @moduledoc """
  Turns rename errors returned by the engine into messages for the user.
  """

  @type reason ::
          :index_not_ready
          | {:search_failed, term()}
          | {:invalid_name, String.t()}
          | {:invalid_module_name, String.t()}
          | {:module_already_exists, String.t()}
          | {:file_already_exists, Path.t()}
          | {:stale_reference, Path.t(), Forge.Document.Range.t()}
          | {:nested_declaration, Path.t(), Forge.Document.Range.t()}
          | {:name_conflict, {module(), atom(), arity()},
             :already_defined | {:imported, module()}}
          | {:unsupported_rename, {module(), atom(), arity()}, term()}

  @spec message(reason()) :: String.t()
  def message(:index_not_ready) do
    "Cannot rename yet: the project is still being indexed."
  end

  def message({:search_failed, reason}) do
    "Cannot rename: the search index could not be queried (#{inspect(reason)})."
  end

  def message({:invalid_name, new_name}) do
    "#{inspect(new_name)} is not a valid function name. " <>
      "Use a lowercase identifier (optionally ending in ? or !) that is not a reserved word."
  end

  def message({:invalid_module_name, new_name}) do
    "#{inspect(new_name)} is not a valid module name. " <>
      "Use names that start with an uppercase letter, separated by dots."
  end

  def message({:module_already_exists, module}) do
    "Cannot rename: the module `#{module}` already exists"
  end

  def message({:file_already_exists, path}) do
    "Cannot rename: the file #{path} already exists"
  end

  def message({:stale_reference, path, %Forge.Document.Range{} = range}) do
    "Cannot rename: the code at #{path}:#{range.start.line} " <>
      "no longer matches the search index. Save all files, wait for the project to " <>
      "recompile and re-index, then try again."
  end

  def message({:nested_declaration, path, %Forge.Document.Range{} = range}) do
    "Cannot rename: the module declared at #{path}:#{range.start.line} " <>
      "is nested in another module and its new name is outside of it"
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
