defmodule Forge.CodeIntelligence.ModuleAttribute do
  @moduledoc """
  A module attribute from the current module.
  """

  defstruct [:definition, :type, doc: :none]

  @type t :: t(any())
  @type t(type) :: %__MODULE__{
          definition: String.t(),
          doc: String.t() | :none,
          type: type
        }

  @doc false
  def from_use(annotation) do
    %__MODULE__{
      definition: annotation
    }
  end

  @doc false
  def from_elixir_sense(%{kind: :attribute, name: name, docs: docs}) do
    %__MODULE__{
      definition: "@" <> name,
      doc: docs
    }
  end
end
