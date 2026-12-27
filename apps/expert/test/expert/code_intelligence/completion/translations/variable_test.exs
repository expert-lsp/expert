defmodule Expert.CodeIntelligence.Completion.Translations.VariableTest do
  use Expert.Test.Expert.CompletionCase

  alias GenLSP.Enumerations.CompletionItemKind

  test "variables are completed", %{project: project} do
    source = ~q[
      def my_function do
        stinky = :smelly
        st|
      end
    ]

    assert {:ok, completion} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.variable())

    assert completion.label == "stinky"
    assert completion.detail == "stinky"

    assert apply_completion(completion) == ~q[
      def my_function do
        stinky = :smelly
        stinky
      end
    ]
  end

  if Version.match?(System.version(), ">= 1.18.0") do
    test "capture arguments are completed", %{project: project} do
      source = ~q[
        def my_function(list) do
          Enum.map(list, &(&1|
        end
      ]

      assert {:ok, completion} =
               project
               |> complete(source)
               |> fetch_completion(kind: CompletionItemKind.variable())

      assert completion.label == "&1"

      assert apply_completion(completion) == ~q[
        def my_function(list) do
          Enum.map(list, &(&1
        end
      ]
    end
  end

  test "the context of a test is returned", %{project: project} do
    source = ~q[
      defmodule MyTest do
        use ExUnit.Case

        test "something", %{conn: conn} do
          co|
        end
      end
    ]

    assert {:ok, completion} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.variable())

    assert completion.label == "conn"
  end

  test "the context of a setup is returned", %{project: project} do
    source = ~q[
      defmodule MyTest do
        use ExUnit.Case

        setup %{conn: conn} do
          co|
        end
      end
    ]

    assert {:ok, completion} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.variable())

    assert completion.label == "conn"
  end

  test "the parameters of a quoted function are returned", %{project: project} do
    source = ~q[
      defmodule MyMacros do
        defmacro __using__(opts) do
          quote do
            def run(user) do
              us|
            end
          end
        end
      end
    ]

    assert {:ok, completion} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.variable())

    assert completion.label == "user"
  end

  test "a variable of an earlier clause is not returned", %{project: project} do
    source = ~q[
      def my_function(result) do
        case result do
          {:ok, value} -> value
          other -> va|
        end
      end
    ]

    assert {:error, :not_found} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.variable())
  end

  test "all variables are returned", %{project: project} do
    source = ~q[
    def my_function do
      var_1 = 3
      var_2 = 5
      va|
    end
    ]

    assert {:ok, [c1, c2]} =
             project
             |> complete(source)
             |> fetch_completion(kind: CompletionItemKind.variable())

    assert c1.label == "var_1"
    assert c2.label == "var_2"
  end

  test "the pin operator is kept when nothing is typed after it", %{project: project} do
    source = ~q[
      def my_function(result) do
        stinky = :smelly
        {:ok, ^|} = result
      end
    ]

    assert {:ok, completion} =
             project
             |> complete(source)
             |> fetch_completion("stinky")

    assert apply_completion(completion) == ~q[
      def my_function(result) do
        stinky = :smelly
        {:ok, ^stinky} = result
      end
    ]
  end
end
