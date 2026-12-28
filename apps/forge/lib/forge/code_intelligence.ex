defmodule Forge.CodeIntelligence do
  @moduledoc """
  Entities recognised from code-intelligence data.
  """

  alias Forge.CodeIntelligence.Docs
  alias Forge.CodeIntelligence.ModuleAttribute
  alias Forge.CodeIntelligence.ReservedKeyword
  alias Forge.CodeIntelligence.Variable

  @type t ::
          Docs.t()
          | Docs.Entry.t()
          | ModuleAttribute.t()
          | ReservedKeyword.t()
          | Variable.t()
end
