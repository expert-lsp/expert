defmodule Expert.CodeIntelligence.Completion.ContextualTest do
  use Expert.Test.Expert.CompletionCase
  use Patch

  alias Expert.EngineApi
  alias Expert.Integrations
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Forge.Completion.Candidate
  alias GenLSP.Structures.CompletionList

  test "contextual completions override ordinary completion", %{project: project} do
    patch(Integrations, :complete, {
      :override,
      [{snippet("context", "contextual"), []}],
      true,
      []
    })

    ordinary = %Candidate.Module{
      name: "OrdinaryModule",
      full_name: "OrdinaryModule",
      metadata: %{}
    }

    patch(EngineApi, :complete, {[ordinary], []})

    assert [%{label: "context"} = item] = complete(project, "con|")
    assert apply_completion(item) == "contextual"
  end

  test "contextual completions augment ordinary completion", %{project: project} do
    patch(Integrations, :complete, {
      :augment,
      [{snippet("context", "contextual"), []}],
      true,
      [:wrap_list]
    })

    ordinary = %Candidate.Module{
      name: "OrdinaryModule",
      full_name: "OrdinaryModule",
      metadata: %{}
    }

    patch(EngineApi, :complete, {[ordinary], []})

    assert [%{label: "context"}, %{label: "OrdinaryModule"} = ordinary] =
             complete(project, "con|")

    assert apply_completion(ordinary) == "[OrdinaryModule]"
  end

  test "candidate transforms apply before an override is translated", %{project: project} do
    patch(Integrations, :complete, {
      :override,
      [{snippet(":read", ":read"), [:wrap_list]}],
      true,
      []
    })

    assert [%{label: ":read"} = item] = complete(project, ":r|")
    assert apply_completion(item) == "[:read]"
  end

  test "contextual completions go in at the cursor where nothing is typed", %{project: project} do
    contextual(%Result{
      mode: :augment,
      candidates: [%Candidate.Generic{label: "where", snippet: "where: $0", kind: :field}],
      incomplete?: true
    })

    assert [item] = complete(project, "    My.Query.from(User, |")
    assert apply_completion(item) == "    My.Query.from(User, where: $0"

    assert [item] = complete(project, "    from(|")
    assert apply_completion(item) == "    from(where: $0"
  end

  test "contextual completions replace the whole alias before the cursor", %{project: project} do
    contextual(%Result{
      mode: :augment,
      candidates: [
        %Candidate.Generic{label: "Ecto.Enum", insert_text: "Ecto.Enum", kind: :type_parameter}
      ],
      incomplete?: true
    })

    assert [item] = complete(project, "    field(:status, Ecto.En|)")
    assert apply_completion(item) == "    field(:status, Ecto.Enum)"
  end

  test "indexed callable placeholders survive contextual translation", %{project: project} do
    patch(Integrations, :complete, {
      :override,
      [
        {%Candidate.Function{
           name: "set_attribute",
           arity: 2,
           argument_names: ["arg1", "arg2"],
           origin: "My.Builtins",
           type: :function,
           visibility: :public,
           metadata: %{}
         }, []}
      ],
      true,
      []
    })

    assert [%{label: "set_attribute(arg1, arg2)"} = item] = complete(project, "set|")
    assert apply_completion(item) == "set_attribute(${1:arg1}, ${2:arg2})"
  end

  test "ignored contextual completion uses ordinary completion", %{project: project} do
    patch(Integrations, :complete, :ignore)

    ordinary = %Candidate.Module{
      name: "OrdinaryModule",
      full_name: "OrdinaryModule",
      metadata: %{}
    }

    patch(EngineApi, :complete, {[ordinary], []})

    assert [%{label: "OrdinaryModule"}] = complete(project, "Ord|")
  end

  test "contextual results remain incomplete", %{project: project} do
    patch(Integrations, :complete, {
      :override,
      [{snippet("context", "contextual"), []}],
      true,
      []
    })

    assert %CompletionList{is_incomplete: true, items: [%{label: "context"}]} =
             complete(project, "con|", as_list: false)
  end

  defp snippet(label, text) do
    %Candidate.Snippet{
      label: label,
      snippet: text,
      detail: "Contextual",
      priority: :contextual,
      kind: :field
    }
  end

  defp contextual(%Result{} = result) do
    patch(EngineApi, :complete, {[], []})
    patch(SemanticMetadata, :complete, result)
  end
end
