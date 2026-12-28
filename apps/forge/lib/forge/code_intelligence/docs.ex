defmodule Forge.CodeIntelligence.Docs do
  @moduledoc """
  A documentation entry for a module.
  """

  alias Forge.CodeIntelligence.Docs.Entry

  defstruct [
    :module,
    doc: :none,
    functions_and_macros: %{},
    callbacks: %{},
    types: %{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          module: module(),
          doc: Entry.content(),
          functions_and_macros: %{optional(atom()) => [Entry.t(:function | :macro)]},
          callbacks: %{optional(atom()) => [Entry.t(:callback | :macrocallback)]},
          types: %{optional(atom()) => [Entry.t(:type)]},
          metadata: Entry.metadata()
        }

  @known_metadata [:since, :deprecated, :behaviours]

  @doc false
  def from_docs_v1(module, {:docs_v1, _anno, _lang, _format, doc, meta, entries}, defs) do
    entries_by_kind = Enum.group_by(entries, &doc_kind/1)
    function_entries = Map.get(entries_by_kind, :function, [])
    macro_entries = Map.get(entries_by_kind, :macro, [])
    callback_entries = Map.get(entries_by_kind, :callback, [])
    macrocallback_entries = Map.get(entries_by_kind, :macrocallback, [])
    type_entries = Map.get(entries_by_kind, :type, [])

    %__MODULE__{
      module: module,
      doc: Entry.parse_doc(doc),
      functions_and_macros: parse_entries(module, function_entries ++ macro_entries, defs.spec),
      callbacks: parse_entries(module, callback_entries ++ macrocallback_entries, defs.callback),
      types: parse_entries(module, type_entries, defs.type),
      metadata: Map.take(meta, @known_metadata)
    }
  end

  def from_elixir_sense(%{kind: :module, docs: docs, metadata: meta, module: module}) do
    %__MODULE__{
      module: module,
      doc: Entry.parse_doc(docs),
      metadata: Map.take(meta, @known_metadata)
    }
  end

  defp doc_kind({{kind, _name, _arity}, _anno, _sig, _doc, _meta}), do: kind

  defp parse_entries(module, raw_entries, defs) do
    for raw_entry <- raw_entries, reduce: %{} do
      entries ->
        entry = Entry.from_docs_v1(module, raw_entry, defs)
        Map.update(entries, entry.name, [entry], &[entry | &1])
    end
  end
end
