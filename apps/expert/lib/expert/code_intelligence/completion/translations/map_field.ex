defmodule Expert.CodeIntelligence.Completion.Translations.MapField do
  alias Expert.CodeIntelligence.Completion.Translatable
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias GenLSP.Enumerations.CompletionItemKind

  defimpl Translatable, for: Candidate.MapField do
    def translate(%Candidate.MapField{} = map_field, builder, %Env{} = env) do
      builder.plain_text(env, map_field.name,
        detail: map_field.type || map_field.name,
        label: map_field.name,
        kind: CompletionItemKind.field()
      )
    end
  end
end
