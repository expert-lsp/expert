defmodule Expert.CodeIntelligence.Completion.Translations.MapField do
  alias Expert.CodeIntelligence.Completion.SortScope
  alias Expert.CodeIntelligence.Completion.Translatable
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias GenLSP.Enumerations.CompletionItemKind

  defimpl Translatable, for: Candidate.MapField do
    def translate(%Candidate.MapField{} = map_field, builder, %Env{} = env) do
      env
      |> builder.plain_text(map_field.name,
        detail: map_field.name,
        label: map_field.name,
        kind: CompletionItemKind.field()
      )
      # The keys of `state` in `state[|` come first
      |> builder.set_sort_scope(SortScope.module(0))
    end
  end
end
