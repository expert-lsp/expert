defmodule Forge.CodeIntelligence.Variable do
  @moduledoc """
  A variable in the current document.
  """

  defstruct [:definition, :type]

  @type t :: t(any())
  @type t(type) :: %__MODULE__{
          definition: String.t(),
          type: type
        }

  @doc false
  def from_use(name) do
    %__MODULE__{
      definition: name
    }
  end

  @doc false
  def from_elixir_sense(%{kind: :variable, name: name, type: type}) do
    %__MODULE__{
      definition: name,
      type: type
    }
  end
end
