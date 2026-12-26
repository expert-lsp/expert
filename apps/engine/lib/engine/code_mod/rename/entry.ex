defmodule Engine.CodeMod.Rename.Entry do
  @moduledoc """
  A module definition or reference found in the current source, with the fields
  used exclusively for renaming, such as `edit_range`.
  """
  alias Forge.Document.Range
  alias Forge.Search.Indexer.Entry

  @type t :: %__MODULE__{
          path: Forge.path(),
          subject: String.t(),
          range: Range.t(),
          edit_range: Range.t(),
          replacement: String.t() | nil,
          subtype: Entry.entry_subtype()
        }

  defstruct [
    :path,
    :subject,
    :range,
    :edit_range,
    :replacement,
    :subtype
  ]
end
