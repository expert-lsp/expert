defmodule Engine.CompletionWithoutAnalysisTest do
  use ExUnit.Case, async: false

  import Forge.Test.CursorSupport
  import Forge.Test.Fixtures

  alias Engine.CodeMod.Format.Cache
  alias Engine.Completion
  alias Forge.Ast
  alias Forge.Ast.Env
  alias Forge.Document

  setup do
    project = project()
    start_supervised!(Document.Store)
    start_supervised!({Cache, project: project, refresh_interval: :timer.hours(1)})
    {:ok, project: project}
  end

  for source <- [
        "Enum.ma|",
        "%MapSe|",
        "%Version.Requir|",
        "defmodule M do\n  def f(argument) do\n    argu|\n  end\nend"
      ] do
    test "elixir_sense_expand/1 doesn't depend on the analysis: #{inspect(source)}", %{
      project: project
    } do
      {position, document} = pop_cursor(unquote(source), as: :document)
      {:ok, env} = Env.new(project, Ast.analyze(document), position)

      with_analysis = Completion.elixir_sense_expand(env)
      assert with_analysis != []
      assert Completion.elixir_sense_expand(%Env{env | analysis: nil}) == with_analysis
    end
  end
end
