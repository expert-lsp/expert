defmodule Expert.CodeIntelligence.Completion.Translations.GenericTest do
  use Expert.Test.Expert.CompletionCase
  use Patch

  alias Expert.EngineApi
  alias Forge.Completion.Candidate
  alias GenLSP.Enumerations.CompletionItemKind
  alias GenLSP.Structures.MarkupContent

  test "completes a generic candidate with its detail and documentation", %{project: project} do
    patch(
      EngineApi,
      :complete,
      {[
         %Candidate.Generic{
           label: "email",
           detail: "Field",
           documentation: "The email field",
           kind: :field
         }
       ], []}
    )

    assert {:ok, completion} =
             project
             |> complete("user.em|")
             |> fetch_completion(kind: CompletionItemKind.field())

    assert completion.label == "email"
    assert completion.detail == "Field"
    assert %MarkupContent{value: "The email field"} = completion.documentation
    assert apply_completion(completion) == "user.email"
  end

  test "applies a generic snippet after the typed atom prefix", %{project: project} do
    patch(
      EngineApi,
      :complete,
      {[
         %Candidate.Generic{
           label: "{:array, inner_type}",
           detail: "Type",
           kind: :type_parameter,
           insert_text: "array, inner_type}",
           snippet: "array, ${1:inner_type}}"
         }
       ], []}
    )

    assert {:ok, completion} =
             project
             |> complete("field :tags, {:ar|")
             |> fetch_completion(kind: CompletionItemKind.type_parameter())

    assert apply_completion(completion) == "field :tags, {:array, ${1:inner_type}}"
  end

  test "the keys of a map are completed in the brackets", %{project: project} do
    source = ~q"""
      defmodule MyModule do
        def my_function(count) do
          settings = %{theme: "dark", size: count}
          settings[:th|]
        end
      end
    """

    assert {:ok, completion} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.enum_member())

    assert completion.label == ":theme"
    assert completion.detail == "binary()"
    assert apply_completion(completion) =~ "settings[:theme]"
  end

  test "the patterns of the value are completed in a case", %{project: project} do
    source = ~q"""
      defmodule MyModule do
        def my_function(settings) do
          case Map.fetch(settings, :theme) do
            |
          end
        end
      end
    """

    assert {:ok, completions} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.enum_member())

    assert [error, both, ok] = Enum.sort_by(completions, & &1.label)

    assert error.label == ":error ->"
    assert both.label == ":error -> … {:ok, value} -> …"
    assert ok.label == "{:ok, value} ->"
    assert apply_completion(ok) =~ "      {:ok, ${1:value}} ->\n  $2\n    end"
  end
end
