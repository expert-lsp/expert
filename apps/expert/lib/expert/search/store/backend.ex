defmodule Expert.Search.Store.Backend do
  @moduledoc """
  Behaviour for project-scoped search store backends.
  """

  alias Expert.Search.Indexer.ModuleRegistry
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  @type version :: pos_integer()
  @type priv_state :: term()
  @type load_state :: :empty | :stale
  @type field_name :: atom()
  @type name :: term()
  @type wildcard :: :_
  @type subject_query :: Entry.subject() | wildcard()
  @type type_query :: Entry.entry_type() | wildcard()
  @type subtype_query :: Entry.entry_subtype() | wildcard()
  @type block_structure :: %{Entry.block_id() => block_structure()} | %{}
  @type batch :: %{
          definitions: [{Entry.t(), term()}],
          refs: [term()],
          structures: [Entry.t()],
          integrations: [Entry.t()],
          rows: non_neg_integer(),
          max_ids: %{Path.t() => Entry.entry_id()}
        }
  @type module_row :: {Path.t(), String.t(), atom() | nil, ModuleRegistry.stored_exports()}
  @type replacement(result) ::
          (([batch()] -> :ok | {:error, term()}) ->
             {:ok, result} | {:error, term()})
  @callback new(Project.t()) :: {:ok, priv_state()} | {:error, any()}
  @callback prepare(priv_state()) :: {:ok, load_state()} | {:error, any()}
  @callback sync(Project.t()) :: :ok | {:error, any()}
  @callback insert(Project.t(), [Entry.t()]) :: :ok | {:error, any()}
  @callback drop(Project.t()) :: boolean() | :ok | {:error, any()}
  @callback destroy(Project.t()) :: :ok | {:error, any()}
  @callback path_to_ids(Project.t()) :: %{Path.t() => Entry.entry_id()} | {:error, any()}
  @callback modules(Project.t()) :: [module_row()] | {:error, any()}
  @callback replace_modules(Project.t(), [module_row()]) :: :ok | {:error, any()}
  @callback update_modules(Project.t(), [module_row()], [Path.t()]) :: :ok | {:error, any()}
  @callback search_definitions(Project.t(), String.t(), type_query(), excluded :: [Path.t()]) ::
              [Entry.t()] | {:error, any()}
  @callback replace_all(Project.t(), replacement(term())) ::
              {:ok, term()} | {:error, term()}
  @callback delete_by_path(Project.t(), Path.t()) :: {:ok, [Entry.entry_id()]} | {:error, any()}
  @callback apply_index_update(Project.t(), [Entry.t()] | replacement(term()), [Path.t()]) ::
              {:ok, [Entry.entry_id()]} | {:ok, [Entry.entry_id()], term()} | {:error, any()}
  @callback structure_for_path(Project.t(), Path.t()) ::
              {:ok, block_structure()} | :error | {:error, any()}
  @callback find_by_subject(Project.t(), subject_query(), type_query(), subtype_query()) ::
              [
                Entry.t()
              ]
              | {:error, any()}
  @callback find_by_subjects(Project.t(), [Entry.subject()], type_query(), subtype_query()) ::
              [Entry.t()] | {:error, any()}
  @callback find_by_caller(Project.t(), Entry.caller(), Path.t(), type_query(), subtype_query()) ::
              [Entry.t()] | {:error, any()}
  @callback find_by_prefix(Project.t(), subject_query(), type_query(), subtype_query()) ::
              [
                Entry.t()
              ]
              | {:error, any()}
  @callback find_module_names(Project.t(), prefix :: String.t()) :: [String.t()] | {:error, any()}
  @callback find_in_module(Project.t(), module :: String.t(), prefix :: String.t()) ::
              [Entry.t()] | {:error, any()}
  @callback find_by_ids(Project.t(), [Entry.entry_id()], type_query(), subtype_query()) ::
              [
                Entry.t()
              ]
              | {:error, any()}
  @callback find_by_paths(Project.t(), [Path.t()], type_query(), subtype_query()) ::
              [Entry.t()] | {:error, any()}
  @callback siblings(Project.t(), Entry.t()) ::
              [Entry.t()] | :error | {:ok, [Entry.t()]} | {:error, any()}
  @callback parent(Project.t(), Entry.t()) :: {:ok, Entry.t()} | :error | {:error, any()}

  @callback encode_batch([Entry.t()]) :: batch()

  @optional_callbacks sync: 1
end
