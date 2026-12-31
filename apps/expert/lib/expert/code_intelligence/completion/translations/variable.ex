defmodule Expert.CodeIntelligence.Completion.Translations.Variable do
  alias Expert.CodeIntelligence.Completion.SortScope
  alias Expert.CodeIntelligence.Completion.Translatable
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias GenLSP.Enumerations.CompletionItemKind

  defimpl Translatable, for: Candidate.Variable do
    def translate(variable, builder, %Env{} = env) do
      env
      |> builder.plain_text(variable.name,
        detail: variable.type || variable.name,
        kind: CompletionItemKind.variable(),
        label: variable.name
      )
      |> builder.set_sort_scope(SortScope.variable(priority(variable)))
    end

    defp priority(%Candidate.Variable{key?: true}), do: 0
    # The call at the cursor takes another type for this argument
    defp priority(%Candidate.Variable{rejected?: true}), do: 2
    defp priority(_variable), do: 1
  end
end
