defmodule Engine.Completion.Documentation do
  @moduledoc """
  Summaries and argument names from documentation.
  """

  import Forge.Logging

  alias Engine.CodeMod.Format.Cache
  alias Engine.Completion.Context
  alias Engine.Modules
  alias Forge.Ast
  alias Forge.CodeIntelligence.Docs
  alias Forge.Completion.Candidate
  alias Forge.Project

  @doc """
  Returns the documentation when it is text.
  """
  def doc(doc) when is_binary(doc), do: doc
  def doc(_doc), do: nil

  @doc """
  Returns the documentation entries of a module.
  """
  def docs(module) do
    case Engine.CodeIntelligence.Docs.for_module(module, []) do
      {:ok, %Docs{} = docs} -> docs
      _error -> %Docs{}
    end
  end

  @doc """
  Returns the first paragraph of a module's documentation.
  """
  def module_summary(module) do
    with {:ok, module} <- module_from_string(module),
         {:ok, {:docs_v1, _, _, _, module_doc, _, _}} <- fetch_docs(module) do
      summary(module_doc)
    else
      _ -> nil
    end
  end

  @doc """
  Returns the first paragraph of a function's documentation and its specs.

  Falls back to the documentation of the callback it implements.
  """
  def function_summary(module, name, arity) do
    with {:ok, module} <- module_from_string(module),
         {:ok, name} <- Modules.from_string(name) do
      callbacks =
        for behaviour <- Context.compiled_behaviours(module), do: docs(behaviour).callbacks

      entries =
        for functions <- [docs(module).functions_and_macros | callbacks],
            entry = find_entry(functions[name] || [], arity),
            do: entry

      specs = Enum.find_value(entries, [], &(&1.defs != [] && &1.defs))

      %{
        summary: Enum.find_value(entries, &(is_binary(&1.doc) && first_paragraph(&1.doc))),
        spec: if(specs != [], do: Enum.map_join(specs, "\n", &"@spec #{&1}"))
      }
    else
      :error -> nil
    end
  end

  defp module_from_string(":" <> module), do: Modules.from_string(module)
  defp module_from_string(module), do: Modules.from_string("Elixir." <> module)

  # Default arguments also define the lower arities
  defp find_entry(entries, arity) do
    entries
    |> Enum.sort_by(& &1.arity)
    |> Enum.find(&(&1.arity >= arity))
  end

  @doc """
  Returns the argument names of each callable, and whether it is written with parentheses.
  """
  def callables(%Project{} = project, path, callables) do
    locals_without_parens = locals_without_parens(project, path)

    for {name, arity, signature} <- callables do
      parens? = not local_without_parens?(String.to_atom(name), arity, locals_without_parens)
      {argument_names(signature, arity, locals_without_parens), parens?}
    end
  end

  defp argument_names(signature, arity, locals_without_parens) when is_binary(signature) do
    with {:ok, quoted, _comments} <- Ast.from(signature),
         {:ok, arguments} <- call_arguments(quoted),
         arguments = Ast.parameters_for_arity(arguments, arity),
         # `%{}` is documented without its argument
         true <- length(arguments) == arity do
      Enum.map(arguments, fn
        {name, _, context} when is_atom(name) and is_atom(context) ->
          Atom.to_string(name)

        # Erlang's docs name the arguments as in `map(Fun, List1)`
        {:__aliases__, _, [name]} ->
          name |> Atom.to_string() |> Macro.underscore()

        argument ->
          Sourceror.to_string(argument, locals_without_parens: locals_without_parens)
      end)
    else
      _error -> nil
    end
  end

  defp argument_names(nil, _arity, _locals_without_parens), do: nil

  # A callback's signature is its spec: `name(arg :: type, type) :: return when ...`
  defp call_arguments({:when, _, [call, _guards]}), do: call_arguments(call)
  defp call_arguments({:@, _, [{_kind, _, [type]}]}), do: call_arguments(type)

  # A lone `unquote_splicing(expr)` is parsed as a block
  defp call_arguments({:__block__, _, [call]}), do: call_arguments(call)

  # Erlang's docs only have `name/arity` for some functions
  defp call_arguments({:/, _, _}), do: :error

  defp call_arguments({:"::", _, [{_name, _, arguments}, _return]}) when is_list(arguments) do
    {:ok,
     arguments
     |> Enum.with_index(1)
     |> Enum.map(fn
       {{:"::", _, [name, _type]}, _index} -> name
       {{name, _, context} = variable, _index} when is_atom(name) and is_atom(context) -> variable
       {{type, _, []}, _index} when is_atom(type) -> {type, [], nil}
       {_type, index} -> {:"arg#{index}", [], nil}
     end)}
  end

  defp call_arguments({_name, _, arguments}) when is_list(arguments), do: {:ok, arguments}
  defp call_arguments(_quoted), do: :error

  defp locals_without_parens(%Project{} = project, path) do
    fetch_result =
      timed_log("formatter for file", fn ->
        Cache.fetch_formatter(project, path)
      end)

    case fetch_result do
      {:ok, _formatter, opts} ->
        Keyword.fetch!(opts, :locals_without_parens)

      :error ->
        []
    end
  end

  defp local_without_parens?(fun, arity, locals_without_parens) do
    arity > 0 and
      ({fun, arity} in locals_without_parens or {fun, :*} in locals_without_parens)
  end

  # Reading the docs from the file skips the rest of the beam. A module compiled
  # in this VM is loaded without a path, so we search for its file.
  defp fetch_docs(module) do
    path =
      case :code.which(module) do
        [_ | _] = path -> path
        _no_path -> :code.where_is_file(~c"#{module}.beam")
      end

    if is_list(path), do: Modules.fetch_docs(path), else: :error
  end

  @doc """
  Returns the signature and summary of the functions of a module that match the hint.
  """
  def function_docs(module, hint) do
    entries =
      case fetch_docs(module) do
        {:ok, {:docs_v1, _, _, _, _, _, entries}} -> entries
        _ -> []
      end

    for {{kind, name, arity}, _anno, signature, doc, metadata} <- entries,
        kind in [:function, :macro],
        name = Atom.to_string(name),
        defaults = Map.get(metadata, :defaults, 0),
        callable_arity <- (arity - defaults)..arity//1,
        Candidate.matches?(name, callable_arity, hint),
        into: %{} do
      {{name, callable_arity},
       %{
         defined_arity: arity,
         signature: List.first(signature),
         summary: summary(doc),
         deprecated: metadata[:deprecated]
       }}
    end
  end

  defp summary(%{"en" => doc}), do: first_paragraph(doc)
  defp summary(_doc), do: nil

  defp first_paragraph(doc), do: doc |> String.split("\n\n", parts: 2) |> hd() |> String.trim()
end
