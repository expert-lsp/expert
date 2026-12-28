defmodule Forge.CodeIntelligence.Docs.Entry do
  @moduledoc """
  A documentation entry for a named entity within a module.
  """

  defstruct [
    :module,
    :kind,
    :name,
    :arity,
    signature: [],
    doc: :none,
    metadata: %{},
    defs: []
  ]

  @type t :: t(:function | :macro | :callback | :macrocallback | :type)
  @type t(kind) :: %__MODULE__{
          module: module() | nil,
          kind: kind,
          name: atom(),
          arity: arity(),
          signature: [String.t()],
          doc: content(),
          metadata: metadata(),
          defs: [String.t()]
        }

  @type content :: String.t() | :none | :hidden

  @type metadata :: %{
          optional(:defaults) => pos_integer(),
          optional(:since) => String.t(),
          optional(:guard) => boolean(),
          optional(:opaque) => boolean(),
          optional(:deprecated) => String.t(),
          optional(:behaviours) => [module()]
        }

  @known_metadata [:defaults, :since, :guard, :opaque, :deprecated]

  @doc false
  def from_docs_v1(module, {{kind, name, arity} = def, _anno, signature, doc, meta}, defs \\ %{}) do
    defs = Map.get(defs, def, [])

    %__MODULE__{
      module: module,
      kind: kind,
      name: name,
      arity: arity,
      signature: parse_signature(signature, defs),
      doc: parse_doc(doc),
      metadata: Map.take(meta, @known_metadata),
      defs: defs
    }
  end

  @doc false
  def from_private(module, {kind, name, arity}, defs) do
    %__MODULE__{
      module: module,
      kind: kind,
      name: name,
      arity: arity,
      signature: [generate_signature(name, arity)],
      defs: defs
    }
  end

  @doc false
  def from_elixir_sense(%{
        kind: kind,
        module: module,
        function: function,
        arity: arity,
        args: args,
        metadata: meta,
        specs: specs,
        docs: docs
      })
      when kind in [:function, :macro] do
    %__MODULE__{
      module: module,
      kind: kind,
      name: function,
      arity: arity,
      signature: [generate_signature(function, args)],
      doc: parse_doc(docs),
      metadata: Map.take(meta, @known_metadata),
      defs: specs
    }
  end

  def from_elixir_sense(%{
        kind: :type,
        module: module,
        type: type,
        arity: arity,
        args: args,
        metadata: meta,
        spec: spec,
        docs: docs
      }) do
    %__MODULE__{
      module: module,
      kind: :type,
      name: type,
      arity: arity,
      signature: [generate_signature(type, args)],
      doc: parse_doc(docs),
      metadata: Map.take(meta, @known_metadata),
      defs: [spec]
    }
  end

  defp generate_signature(name, arity) when is_integer(arity) do
    args = for i <- 1..arity//1, do: "arg#{i}"
    "#{name}(#{Enum.join(args, ", ")})"
  end

  defp generate_signature(name, args) when is_list(args) do
    "#{name}(#{Enum.join(args, ", ")})"
  end

  defp parse_signature([], [def | _]) do
    def
    |> String.split("::", parts: 2)
    |> List.first()
    |> String.split(" ", parts: 2)
    |> List.last()
    |> String.trim()
    |> List.wrap()
  end

  defp parse_signature([_ | _] = signature, _defs), do: signature
  defp parse_signature(_signature, _defs), do: []

  @doc false
  def parse_doc(%{"en" => doc}), do: doc
  def parse_doc(atom) when atom in [:none, :hidden], do: atom
  def parse_doc(""), do: :none
  def parse_doc(doc) when is_binary(doc), do: doc
end
