defmodule Expert.Integrations.SemanticMetadata.Completion.Result do
  @moduledoc false

  @type mode :: :augment | :override | :delegate
  @type t :: %__MODULE__{
          mode: mode(),
          candidates: [struct()],
          incomplete?: boolean(),
          delegate: String.t() | nil
        }

  defstruct mode: :augment, candidates: [], incomplete?: false, delegate: nil
end
