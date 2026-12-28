defmodule Forge.CodeIntelligence.ReservedKeyword do
  @moduledoc """
  A reserved keyword within the Elixir language.
  """

  defstruct [:name, :doc]

  @type t :: %__MODULE__{
          name: String.t(),
          doc: String.t()
        }

  @doc false
  def from_elixir_sense(%{kind: :keyword, name: name, docs: docs}) do
    %__MODULE__{
      name: name,
      doc: docs
    }
  end
end
