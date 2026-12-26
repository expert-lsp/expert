defmodule Forge.Document.Changes do
  @moduledoc """
  A `Forge.Document.Container` for text edits.

  This struct is helpful if you need to express one or several text edits in an LSP response.
  It will convert cleanly into either a single `TextEdit` or a list of `TextEdit`s depending on
  whether you passed a single edit or a list of edits.

  Using this struct allows efficient conversions at the language server border, as the document
  doesn't have to be looked up (and possibly read off the filesystem) by the language server.
  """
  use Forge.StructAccess

  alias Forge.Document

  defstruct [:document, :edits, :version, :rename_file]

  defmodule RenameFile do
    @moduledoc """
    Represents a file rename operation during module renaming.
    """
    defstruct [:old_uri, :new_uri]

    @type t :: %__MODULE__{
            old_uri: Forge.uri(),
            new_uri: Forge.uri()
          }

    @spec new(Forge.uri(), Forge.uri()) :: t()
    def new(old_uri, new_uri) do
      %__MODULE__{old_uri: old_uri, new_uri: new_uri}
    end
  end

  @type edits :: Document.Edit.t() | [Document.Edit.t()]
  @type t :: %__MODULE__{
          document: Document.t(),
          edits: edits,
          version: Document.version() | nil,
          rename_file: RenameFile.t() | nil
        }

  @doc """
  Creates a new Changes struct given a document and edits.

  The version defaults to the document's version.
  """
  @spec new(Document.t(), edits()) :: t()
  def new(%Document{} = document, edits) do
    new(document, edits, document.version)
  end

  @doc """
  Creates a new Changes struct with an explicit version.

  Pass `nil` as the version when the client does not have the document open,
  for example when it was only loaded temporarily from disk.
  """
  @spec new(Document.t(), edits(), Document.version() | nil) :: t()
  def new(document, edits, version) do
    %__MODULE__{document: document, edits: edits, version: version}
  end
end
