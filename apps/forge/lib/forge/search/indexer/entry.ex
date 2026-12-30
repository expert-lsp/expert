defmodule Forge.Search.Indexer.Entry do
  use Forge.StructAccess

  alias Forge.Identifier
  alias Forge.Search.Indexer.Source.Block

  @type function_type :: :public | :private | :delegated | :usage | :spec | :import
  @type protocol_type :: :implementation | :definition

  @type entry_type ::
          :ex_unit_describe
          | :ex_unit_test
          | :metadata
          | :module
          | :module_attribute
          | :struct
          | :variable
          | {:protocol, protocol_type()}
          | {:function, function_type()}

  @type subject :: String.t()
  @type caller :: String.t()
  @type entry_subtype :: :reference | :definition | :integration | :block_structure
  @type version :: String.t()
  @type entry_id :: pos_integer()
  @type block_id :: pos_integer() | :root
  @type subject_query :: subject() | {:name, String.t()} | :_
  @type entry_type_query ::
          entry_type()
          | {:protocol, protocol_type() | :_}
          | {:function, function_type() | :_}
          | :_
  @type entry_subtype_query :: entry_subtype() | :_
  @type constraint :: {:type, entry_type_query()} | {:subtype, entry_subtype_query()}
  @type constraints :: [constraint()]

  defstruct [
    :application,
    :id,
    :block_id,
    :block_range,
    :path,
    :range,
    :subject,
    :caller,
    :subtype,
    :type,
    :metadata
  ]

  @type t :: %__MODULE__{
          application: module(),
          id: entry_id(),
          subject: subject(),
          caller: caller() | nil,
          block_id: block_id(),
          block_range: Forge.Document.Range.t() | nil,
          path: Path.t(),
          range: Forge.Document.Range.t(),
          subtype: entry_subtype(),
          type: entry_type(),
          metadata: nil | map()
        }
  @type datetime_format :: :erl | :unix | :datetime
  @type date_type :: :calendar.datetime() | integer() | DateTime.t()

  defguard is_structure(entry) when entry.type == :metadata and entry.subtype == :block_structure
  defguard is_block(entry) when entry.id == entry.block_id

  @doc """
  Creates a new entry by copying the passed-in entry.

  The returned entry will have the same fields set as the one passed in,
  but a different id.
  You can also pass in a keyword list of overrides, which will overwrit values in
  the returned struct.
  """
  def copy(%__MODULE__{} = orig, overrides \\ []) when is_list(overrides) do
    %__MODULE__{orig | id: Identifier.next_global!()}
    |> struct(overrides)
  end

  def block_structure(path, structure) do
    %__MODULE__{
      id: Identifier.next_global!(),
      path: path,
      subject: structure,
      type: :metadata,
      subtype: :block_structure
    }
  end

  @doc """
  Creates portable metadata owned by an integration.

  The payload must not contain dependency structs.
  """
  def integration(path, provider, kind, owner_module, payload) when is_binary(path) do
    %__MODULE__{
      block_id: :root,
      id: Identifier.next_global!(),
      metadata: %{
        owner_module: module_name(owner_module),
        payload: payload
      },
      path: path,
      subject: integration_subject(provider, kind, owner_module),
      subtype: :integration,
      type: :metadata
    }
  end

  def integration_subject(provider, kind, owner_module) do
    integration_subject_prefix(provider, kind) <> module_name(owner_module)
  end

  @doc """
  Returns the search subject prefix for integration metadata.

  An owner can be provided to match metadata nested below that owner.
  """
  @spec integration_subject_prefix(String.t(), atom()) :: String.t()
  @spec integration_subject_prefix(String.t(), atom(), module() | String.t()) :: String.t()
  def integration_subject_prefix(provider, kind) do
    "$integration/#{provider}/#{kind}/"
  end

  def integration_subject_prefix(provider, kind, owner_module) do
    integration_subject(provider, kind, owner_module) <> "/"
  end

  def reference(path, %Block{} = block, subject, type, range, application) do
    new(path, Identifier.next_global!(), block.id, subject, type, :reference, range, application)
  end

  def definition(path, %Block{} = block, subject, type, range, application) do
    new(path, Identifier.next_global!(), block.id, subject, type, :definition, range, application)
  end

  def block_definition(
        path,
        %Block{} = block,
        subject,
        type,
        block_range,
        detail_range,
        application
      ) do
    definition =
      definition(
        path,
        block.id,
        block.parent_id,
        subject,
        type,
        detail_range,
        application
      )

    %__MODULE__{definition | block_range: block_range}
  end

  defp definition(path, id, block_id, subject, type, range, application) do
    new(path, id, block_id, subject, type, :definition, range, application)
  end

  defp new(path, id, block_id, subject, type, subtype, range, application) do
    %__MODULE__{
      application: application,
      block_id: block_id,
      id: id,
      path: path,
      range: range,
      subject: subject,
      subtype: subtype,
      type: type
    }
  end

  def block?(%__MODULE__{} = entry) do
    is_block(entry)
  end

  @spec updated_at(t()) :: date_type() | nil
  @spec updated_at(t(), datetime_format) :: date_type() | nil
  def updated_at(entry, format \\ :erl)

  def updated_at(%__MODULE__{id: id} = entry, format) when is_integer(id) do
    case format do
      :erl -> Identifier.to_erl(entry.id)
      :unix -> Identifier.to_unix(id)
      :datetime -> Identifier.to_datetime(id)
    end
  end

  def updated_at(%__MODULE__{}, _format) do
    nil
  end

  def put_metadata(%__MODULE__{} = entry, metadata) do
    %__MODULE__{entry | metadata: metadata}
  end

  defp module_name(module) when is_atom(module), do: Atom.to_string(module)
  defp module_name(module) when is_binary(module), do: module
end
