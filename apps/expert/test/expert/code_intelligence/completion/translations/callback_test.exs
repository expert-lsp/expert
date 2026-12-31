defmodule Expert.CodeIntelligence.Completion.Translations.CallbackTest do
  use Expert.Test.Expert.CompletionCase

  alias Forge.Protocol.Convertible
  alias GenLSP.Enumerations.CompletionItemKind

  describe "callback completions" do
    test "suggest callbacks", %{project: project} do
      source = ~q[
        defmodule MyServer do
          use GenServer
          def handle_inf|
        end
      ]

      {:ok, completion} =
        project
        |> complete(source)
        |> fetch_completion(kind: CompletionItemKind.interface())

      assert apply_completion(completion) =~
               "@impl true\ndef handle_info(${1:msg}, ${2:state}) do"
    end

    test "suggest callbacks without def", %{project: project} do
      source = ~q[
        defmodule MyServer do
          use GenServer
          code_ch|
        end
      ]

      {:ok, completion} =
        project
        |> complete(source)
        |> fetch_completion(
          kind: CompletionItemKind.interface(),
          label: "code_change(old_vsn, state, extra)"
        )

      assert {:ok, lsp_edits} = Convertible.to_lsp(completion.text_edit)
      assert [%{range: %{start: %{character: 2}, end: %{character: 9}}}] = List.wrap(lsp_edits)

      assert apply_completion(completion) == """
             defmodule MyServer do
               use GenServer
               @impl true
             def code_change(${1:old_vsn}, ${2:state}, ${3:extra}) do
               $0
             end
             end
             """
    end

    test "suggest callbacks while typing def", %{project: project} do
      source = ~q[
        defmodule MyServer do
          use GenServer
          def|
        end
      ]

      assert {:ok, completion} =
               project
               |> complete(source)
               |> fetch_completion(
                 kind: CompletionItemKind.interface(),
                 label: "handle_info(msg, state)"
               )

      assert apply_completion(completion) =~
               "@impl true\ndef handle_info(${1:msg}, ${2:state}) do"
    end

    test "do not add parens if they're already present", %{project: project} do
      source = ~q[
        defmodule MyServer do
          use GenServer
          def handle_inf|(msg, state)
        end
      ]

      {:ok, completion} =
        project
        |> complete(source)
        |> fetch_completion(kind: CompletionItemKind.interface())

      assert apply_completion(completion) =~
               "@impl true\ndef handle_info(${1:msg}, ${2:state}) do"
    end

    test "does not add second @impl if one is already present", %{project: project} do
      source = ~q[
        defmodule MyServer do
          use GenServer
          @impl true
          def handle_inf|
        end
      ]

      {:ok, completion} =
        project
        |> complete(source)
        |> fetch_completion(kind: CompletionItemKind.interface())

      assert apply_completion(completion) == """
             defmodule MyServer do
               use GenServer
               @impl true
               def handle_info(${1:msg}, ${2:state}) do
               $0
             end
             end
             """
    end
  end
end
