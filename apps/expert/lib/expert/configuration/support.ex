defmodule Expert.Configuration.Support do
  @moduledoc false

  alias GenLSP.Structures.ClientCapabilities

  # To track a new client capability, add a new field and the path to the
  # capability in the `GenLSP.Structures.ClientCapabilities` struct
  # to this mapping:
  @client_capability_mapping [
    code_action_dynamic_registration: [
      :text_document,
      :code_action,
      :dynamic_registration
    ],
    code_action_resolve: [
      :text_document,
      :code_action,
      :resolve_support
    ],
    watched_files_dynamic_registration: [
      :workspace,
      :did_change_watched_files,
      :dynamic_registration
    ],
    hierarchical_symbols: [
      :text_document,
      :document_symbol,
      :hierarchical_document_symbol_support
    ],
    snippet: [
      :text_document,
      :completion,
      :completion_item,
      :snippet_support
    ],
    deprecated: [
      :text_document,
      :completion,
      :completion_item,
      :deprecated_support
    ],
    tags: [
      :text_document,
      :completion,
      :completion_item,
      :tag_support
    ],
    signature_help: [
      :text_document,
      :signature_help
    ],
    document_changes: [
      :workspace,
      :workspace_edit,
      :document_changes
    ],
    work_done_progress: [
      :window,
      :work_done_progress
    ],
    show_message: [
      :window,
      :show_message
    ],
    workspace_configuration: [
      :workspace,
      :configuration
    ],
    resource_operations: [
      :workspace,
      :workspace_edit,
      :resource_operations
    ]
  ]

  defstruct code_action_dynamic_registration: false,
            code_action_resolve: false,
            watched_files_dynamic_registration: false,
            hierarchical_symbols: false,
            snippet: false,
            deprecated: false,
            tags: false,
            signature_help: false,
            document_changes: false,
            work_done_progress: false,
            show_message: false,
            workspace_configuration: false,
            resource_operations: false

  @type t :: %__MODULE__{}

  def new(%ClientCapabilities{} = client_capabilities) do
    defaults =
      for {key, path} <- @client_capability_mapping do
        path = Enum.map(path, &Access.key/1)
        value = get_in(Map.from_struct(client_capabilities), path) || false
        {key, value}
      end

    struct(__MODULE__, defaults)
  end

  def new do
    %__MODULE__{}
  end
end
