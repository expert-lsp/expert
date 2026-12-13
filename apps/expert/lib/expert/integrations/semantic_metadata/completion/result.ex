defmodule Expert.Integrations.SemanticMetadata.Completion.Result do
  @moduledoc false

  @type mode :: :augment
  @type t :: %__MODULE__{mode: mode(), candidates: [struct()], incomplete?: boolean()}

  defstruct mode: :augment, candidates: [], incomplete?: false
end
