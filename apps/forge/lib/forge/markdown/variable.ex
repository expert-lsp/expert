defmodule Forge.Markdown.Variable do
  use Forge.Markdown

  alias Forge.CodeIntelligence.Variable

  @impl Forge.Markdown
  def content(%Variable{} = variable) do
    header = variable.definition |> String.trim() |> code_block()

    [header, "**Kind:** _variable_"]
    |> join_sections(separator())
  end
end
