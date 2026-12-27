defmodule Engine.Completion.Types do
  @moduledoc """
  Type candidates.
  """

  alias Engine.Completion.Documentation
  alias Forge.Ast
  alias Forge.CodeIntelligence.Docs
  alias Forge.Completion.Candidate

  @builtin_types [
    any: [],
    arity: [],
    as_boolean: ["t"],
    atom: [],
    binary: [],
    bitstring: [],
    boolean: [],
    byte: [],
    char: [],
    charlist: [],
    dynamic: [],
    float: [],
    fun: [],
    function: [],
    identifier: [],
    integer: [],
    iodata: [],
    iolist: [],
    keyword: [],
    keyword: ["t"],
    list: [],
    list: ["t"],
    map: [],
    maybe_improper_list: [],
    maybe_improper_list: ["type1", "type2"],
    mfa: [],
    module: [],
    neg_integer: [],
    no_return: [],
    node: [],
    non_neg_integer: [],
    nonempty_binary: [],
    nonempty_bitstring: [],
    nonempty_charlist: [],
    nonempty_improper_list: ["type1", "type2"],
    nonempty_list: [],
    nonempty_list: ["t"],
    nonempty_maybe_improper_list: [],
    nonempty_maybe_improper_list: ["type1", "type2"],
    none: [],
    number: [],
    pid: [],
    port: [],
    pos_integer: [],
    reference: [],
    struct: [],
    term: [],
    timeout: [],
    tuple: []
  ]

  defp local_types(context, module, hint) do
    written =
      for {:@, _, [{kind, _, [{:"::", _, [{name, _, arguments}, _definition]}]}]} <-
            siblings(context.source.code),
          kind in [:type, :typep, :opaque],
          name = Atom.to_string(name),
          Candidate.matches?(name, hint) do
        arguments = for {argument, _, _} <- arguments || [], do: Atom.to_string(argument)
        type_candidate(name, arguments, inspect(module), nil, nil, %{})
      end

    Enum.uniq_by(remote(context, module, hint) ++ written, &{&1.name, &1.arity})
  end

  # Returns the expressions next to the attribute at the cursor. A block with
  # one expression only wraps a literal.
  defp siblings(quoted) do
    Enum.find_value(Ast.cursor_path(quoted), [], fn
      {:__block__, _, [_, _ | _] = expressions} -> expressions
      _node -> nil
    end)
  end

  @doc """
  Returns the built-in types and the types of the module at the cursor.
  """
  def local(context, hint) do
    builtin =
      for {name, arguments} <- @builtin_types,
          name = Atom.to_string(name),
          Candidate.matches?(name, hint),
          do: type_candidate(name, arguments, nil, nil, nil, %{builtin: true})

    case context.cursor_env.module do
      nil -> builtin
      module -> builtin ++ local_types(context, module, hint)
    end
  end

  @doc """
  Returns the types of a module.
  """
  def remote(context, module, hint) do
    types =
      for {_name, entries} <- Documentation.docs(module).types,
          %Docs.Entry{} = entry <- entries,
          name = Atom.to_string(entry.name),
          Candidate.matches?(name, hint),
          do: entry

    signatures =
      for entry <- types,
          do: {Atom.to_string(entry.name), entry.arity, List.first(entry.signature ++ entry.defs)}

    context.env.project
    |> Documentation.callables(context.env.document.path, signatures)
    |> Enum.zip_with(types, fn {argument_names, _parens?}, entry ->
      type_candidate(
        Atom.to_string(entry.name),
        argument_names || [],
        inspect(module),
        Enum.join(entry.defs, "\n"),
        Documentation.doc(entry.doc),
        %{}
      )
    end)
  end

  defp type_candidate(name, argument_names, origin, spec, doc, metadata) do
    %Candidate.Typespec{
      name: name,
      arity: length(argument_names),
      argument_names: argument_names,
      origin: origin,
      signature: "#{name}(#{Enum.join(argument_names, ", ")})",
      spec: spec,
      doc: doc,
      metadata: metadata,
      type: :type_spec
    }
  end
end
