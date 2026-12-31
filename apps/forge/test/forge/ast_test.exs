defmodule Forge.AstTest do
  use ExUnit.Case, async: false
  use Patch

  import ExUnit.CaptureLog
  import Forge.Test.CodeSigil
  import Forge.Test.CursorSupport
  import Forge.Test.PositionSupport
  import Forge.Test.RangeSupport

  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Parser.Spitfire
  alias Forge.Document
  alias Forge.Document.Position
  alias Sourceror.Zipper

  doctest Forge.Ast

  describe "cursor_path/2" do
    defp cursor_path(text) do
      {position, document} = pop_cursor(text, as: :document)
      Ast.cursor_path(document, position)
    end

    test "contains the parent AST" do
      text = ~q[
        defmodule Foo do
          def bar do
            |
          end
        end
      ]

      path = cursor_path(text)

      assert Enum.any?(path, &match?({:def, _, _}, &1))
      assert Enum.any?(path, &match?({:defmodule, _, _}, &1))
    end

    test "returns cursor ast when is not in a container" do
      text = ~q[
        |
        defmodule Foo do
        end
      ]

      path = cursor_path(text)
      assert path == [{:__cursor__, [closing: [line: 1, column: 12], line: 1, column: 1], []}]
    end

    test "returns cursor path even for incomplete code" do
      text = ~q[
        foo(bar do baz, [bat|
      ]

      path = cursor_path(text)
      # Spitfire's fault-tolerant parsing produces a cursor path
      assert not Enum.empty?(path)
      assert Enum.any?(path, &match?({:__cursor__, _, _}, &1))
    end
  end

  describe "calls at cursor" do
    test "returns local call arguments" do
      path = cursor_path("configure modes: [:r|]")

      assert {:ok, "configure", 0, argument, [argument]} = Ast.local_call_at_cursor(path)
      assert Ast.contains_cursor?(argument)
      assert ["configure"] = Ast.enclosing_local_call_names(path)
    end

    test "returns remote call arguments" do
      path = cursor_path("Ash.create(changeset, ups|ert?: true)")

      assert {:ok, {:__aliases__, _, [:Ash]}, :create, 2, 1, argument} =
               Ast.remote_call_at_cursor(path)

      assert Ast.contains_cursor?(argument)
    end

    test "accounts for a piped first argument" do
      path = cursor_path("changeset |> Ash.create(ups|ert?: true)")

      assert {:ok, {:__aliases__, _, [:Ash]}, :create, 2, 1, _argument} =
               Ast.remote_call_at_cursor(path)
    end

    test "reports definition and remote-call ancestry" do
      local_path = cursor_path("def run, do: lo|cal()")
      remote_path = cursor_path("def run, do: Ash.create(record, ups|ert?: true)")

      assert Ast.inside_definition?(local_path)
      refute Ast.remote_call?(local_path)
      assert Ast.inside_definition?(remote_path)
      assert Ast.remote_call?(remote_path)
    end

    test "returns the keyword branch containing the cursor" do
      assert {:ok, ["constraints", "range"]} =
               "attribute :name, :string, constraints: [range: [max: 1, ma|]]"
               |> cursor_path()
               |> Ast.local_call_at_cursor()
               |> elem(3)
               |> Ast.keyword_path_at_cursor()
    end

    test "returns the keyword branch for a cursor inside an expression" do
      assert {:ok, {:from, _, [_binding, options]}} =
               Code.Fragment.container_cursor_to_quoted("from user in User, where: user.na")

      assert {:ok, ["where"]} = Ast.keyword_path_at_cursor(options)
    end
  end

  describe "parameter_names/2" do
    test "returns the names for each arity of a head with defaults" do
      {:ok, {:run, _, parameters}, _comments} =
        Ast.from("run(first \\\\ 1, %{} = second, third \\\\ 3, [])")

      assert Ast.parameter_names(parameters, 2) == ["second", "arg2"]
      assert Ast.parameter_names(parameters, 3) == ["first", "second", "arg3"]
      assert Ast.parameter_names(parameters, 4) == ["first", "second", "third", "arg4"]
    end
  end

  describe "surround_context/2" do
    test "returns the whole name of a multi-letter sigil" do
      for code <- ["|~SIGIL(hello)", "~SIG|IL(hello)", "~SIGIL|(hello)"] do
        {position, document} = pop_cursor(code, as: :document)

        assert {:ok, %{context: {:sigil, ~c"SIGIL"}, begin: {1, 1}, end: {1, 7}}} =
                 document |> Ast.analyze() |> Ast.surround_context(position)
      end
    end
  end

  describe "cursor_fragment/2" do
    defp code_before_cursor(text) do
      {position, document} = pop_cursor(text, as: :document)
      {:ok, quoted} = Ast.cursor_fragment(document, position)
      Sourceror.to_string(quoted)
    end

    test "returns no code in a string, a sigil and a comment" do
      for text <- [
            ~q[name = "abc |"],
            ~q[name = "abc\n|\ndef"],
            ~q[name = """\nabc "def\n|],
            "name = ~s(abc |",
            ~S["#{abc.|],
            ~S[foo("abc #{bar(a|],
            ~S[%{"name" => "abc"|],
            "name =\n# abc |"
          ] do
        {position, document} = pop_cursor(text, as: :document)
        assert Ast.cursor_fragment(document, position) == :error
      end
    end

    test "reads the code after a syntax error" do
      for error <- [
            "foo)",
            "[1)",
            "%{a: 1]",
            "foo(\n|> bar)"
          ] do
        code = code_before_cursor("def run(first) do\n#{error}\nsecond = se|")
        assert code =~ "def run(first) do"
        assert code =~ "second = __cursor__()"
      end
    end

    test "has the cursor in place of the name after a dot" do
      {position, document} = pop_cursor("foo(bar.ba|", as: :document)
      assert {:ok, quoted} = Ast.cursor_fragment(document, position)

      assert [{:__cursor__, _, _}, {:., _, [{:bar, _, _}, _]}, {:foo, _, _}] =
               Ast.cursor_path(quoted)
    end
  end

  describe "path_at/2" do
    defp path_at(text) do
      {position, document} = pop_cursor(text, as: :document)
      Ast.path_at(document, position)
    end

    test "returns an error if the cursor cannot be found in any node" do
      code = ~q[
        |
        defmodule Foo do
        end
      ]

      assert {:error, :not_found} = path_at(code)
    end

    test "returns a path from partial AST when code has syntax errors" do
      code = ~q[
        defmodule |Foo do
      ]

      # With Spitfire's error recovery, we get a partial AST that can be traversed
      assert {:ok, [{:__aliases__, _, [:Foo]} | _]} = path_at(code)
    end

    test "returns a path to the innermost leaf at position" do
      code = ~q[
        defmodule Foo do
          def bar do
            %{foo: |:ok}
          end
        end
      ]

      assert {:ok, [{:__block__, _, [:ok]} | _]} = path_at(code)
    end

    test "returns a path to the innermost branch at position" do
      code = ~q[
        defmodule Foo do
          |
        end
      ]

      assert {:ok, [{:defmodule, _, _}]} = path_at(code)
    end

    test "returns a path containing all ancestors" do
      code = ~q[
        defmodule Foo do
          def |bar do
            :ok
          end
        end
      ]

      assert {:ok,
              [
                {:bar, _, nil},
                {:def, _, _},
                {_, _},
                [{_, _}],
                {:defmodule, _, _}
              ]} = path_at(code)
    end

    test "returns a path when some nodes have no line" do
      code = ~q[
        defmodule Foo do
          @
            when key: {:links, link()} | {:source, String.t()}
          def bar(key), do: key
        end
      ]

      document = Document.new("file:///file.ex", code, 1)

      assert {:ok, [_ | _]} = Ast.path_at(document, position(2, 4))
    end

    test "returns a path to an outer struct node" do
      code = ~q[
        defmodule Foo do
          |%MyStruct{}
        end
      ]

      assert {:ok, [{:%, _, _} | _]} = path_at(code)
    end
  end

  describe "traverse_line" do
    setup do
      text = ~q[
        line = 1
        line = 2
        line = 3
        line = 4
        ""
      ]t

      document = Document.new("file:///file.ex", text, 1)

      {:ok, document: document}
    end

    defp underscore_variable(%Zipper{node: {var_name, meta, nil}} = zipper) do
      Zipper.replace(zipper, {:"_#{var_name}", meta, nil})
    end

    defp underscore_variable(zipper), do: zipper

    defp underscore_variable(%Zipper{node: {_var_name, _meta, nil}} = zipper, acc) do
      zipper = underscore_variable(zipper)
      {zipper, acc + 1}
    end

    defp underscore_variable(zipper, acc), do: {zipper, acc}

    defp modify({:ok, zipper}) do
      %Zipper{node: ast} = Zipper.top(zipper)
      Sourceror.to_string(ast)
    end

    defp modify({:ok, zipper, acc}) do
      {modify({:ok, zipper}), acc}
    end

    test "/3 should only affect the specified line", %{document: doc} do
      converted =
        doc
        |> Ast.traverse_line(2, &underscore_variable/1)
        |> modify()

      assert converted =~ "_line = 2"
      assert converted =~ "line = 1"
      assert converted =~ "line = 3"
      assert converted =~ "line = 4"
    end

    test "/4 should only affect the specified line, and keeps an accumulator", %{document: doc} do
      {converted, acc} =
        doc
        |> Ast.traverse_line(2, 0, &underscore_variable/2)
        |> modify()

      assert acc == 1
      assert converted =~ "_line = 2"
      refute converted =~ "_line = 1"
      refute converted =~ "_line = 3"
    end
  end

  describe "contains_position?/2 single line node" do
    setup do
      {range, code} = pop_range(~q|
        [
          «single_line_call(1, 2, 3)»
        ]
      |)

      [single_line_ast] = ast(code)

      {:ok, [ast: single_line_ast, range: range]}
    end

    test "at the bounds", %{ast: ast, range: range} do
      assert Ast.contains_position?(ast, range.start)
      assert Ast.contains_position?(ast, range.end)
    end

    test "within the node", %{ast: ast, range: range} do
      position = %{range.start | character: range.start.character + 1}
      assert Ast.contains_position?(ast, position)
    end

    test "outside the bounds", %{ast: ast, range: range} do
      %Position{line: start_line, character: start_col} = range.start
      %Position{line: end_line, character: end_col} = range.end

      refute Ast.contains_position?(ast, position(start_line, start_col - 1))
      refute Ast.contains_position?(ast, position(start_line - 1, start_col))
      refute Ast.contains_position?(ast, position(end_line, end_col + 1))
      refute Ast.contains_position?(ast, position(end_line + 1, end_col))
    end
  end

  describe "contains_position?/2 multi line node" do
    setup do
      {range, code} = pop_range(~q|
        [
          «multi_line_call(
            1, 2, 3
          )»
        ]
      |)

      [three_line_ast] = ast(code)

      {:ok, [ast: three_line_ast, range: range]}
    end

    test "at the bounds", %{ast: ast, range: range} do
      assert Ast.contains_position?(ast, range.start)
      assert Ast.contains_position?(ast, range.end)
    end

    test "on the first line", %{ast: ast, range: range} do
      %Position{line: start_line, character: start_col} = range.start

      assert Ast.contains_position?(ast, position(start_line, start_col + 1))
      refute Ast.contains_position?(ast, position(start_line, start_col - 1))
    end

    test "on the last line", %{ast: ast, range: range} do
      %Position{line: end_line, character: end_col} = range.end

      assert Ast.contains_position?(ast, position(end_line, end_col - 1))
      refute Ast.contains_position?(ast, position(end_line, end_col + 1))
    end

    test "within the lines", %{ast: ast, range: range} do
      %Position{line: start_line} = range.start

      assert Ast.contains_position?(ast, position(start_line + 1, 1))
      assert Ast.contains_position?(ast, position(start_line + 1, 1_000))
    end

    test "outside the lines", %{ast: ast, range: range} do
      %Position{line: start_line, character: start_col} = range.start
      %Position{line: end_line, character: end_col} = range.end

      refute Ast.contains_position?(ast, position(start_line - 1, start_col))
      refute Ast.contains_position?(ast, position(end_line + 1, end_col))
    end
  end

  describe "analyze/1" do
    test "creates an analysis from a document with valid ast" do
      code = ~q[
        defmodule Valid do
        end
      ]

      assert %Analysis{} = analysis = analyze(code)
      assert {:defmodule, _, _} = analysis.ast
    end

    test "creates an analysis from a document with invalid ast" do
      code = ~q[
        defmodule Invalid do
      ]

      assert %Analysis{} = analysis = analyze(code)
      # With Spitfire's error recovery, we get a partial AST even for invalid code
      assert {:defmodule, _, _} = analysis.ast
      assert {:error, {_location, _message}, _comments} = analysis.parse_error
      refute analysis.valid?
    end

    test "creates an analysis from a document with incomplete `as` section" do
      code = ~q[
        defmodule Invalid do
          alias Foo, a
        end
      ]

      assert %Analysis{} = analysis = analyze(code)
      assert {:defmodule, _, _} = analysis.ast
    end

    test "handles incomplete imports" do
      code = ~q[
        defmodule Invalid do
          import Other, only: :m
        end
      ]
      assert %Analysis{} = analyze(code)
    end

    test "creates an analysis from a document with an incomplete `else do:`" do
      code = ~q[
        defmodule Invalid do
          def delta(from, to), do: if(to > from, do: 1) else do:

          def span(to, to), do: to

          def span(from, to), do: from
        end
      ]

      assert %Analysis{} = analysis = analyze(code)
      assert {:defmodule, _, _} = analysis.ast
    end

    test "creates an analysis with expanded aliases in a keyword-do implementation" do
      code = ~q[
        defmodule Outer do
          alias Example.Action
          alias Example.Record
          defimpl Action, for: Record, do: (
            |__MODULE__
          )
        end
      ]

      {position, document} = pop_cursor(code, as: :document)
      analysis = Ast.analyze(document)
      assert analysis.valid?
      assert [scope | _] = Analysis.scopes_at(analysis, position)
      assert scope.module == [:Example, :Action, :Example, :Record]

      aliases = Analysis.Scope.alias_map(scope)
      assert aliases[[:__MODULE__]].module == [:Example, :Action, :Example, :Record]
      assert aliases[[:"@protocol"]].module == [:Example, :Action]
      assert aliases[[:"@for"]].module == [:Example, :Record]
    end

    test "ends a keyword-do implementation scope before the next expression" do
      code = ~q[
        defmodule Outer do
          defimpl Action, for: Atom, do: :ok; |__MODULE__
        end
      ]

      {position, document} = pop_cursor(code, as: :document)
      analysis = Ast.analyze(document)
      assert analysis.valid?
      assert [scope | _] = Analysis.scopes_at(analysis, position)
      assert scope.module == [:Outer]
      assert Analysis.Scope.alias_map(scope)[[:__MODULE__]].module == [:Outer]
    end
  end

  describe "parser crash logging" do
    @tag :capture_log
    test "from/1 with Document logs crash with path" do
      patch(Spitfire, :string_to_quoted, fn _string ->
        {:error, :crashed, %CaseClauseError{term: :"}"}, [{Spitfire, :parse, 2, []}]}
      end)

      document = Document.new("file:///path/to/file.ex", "some code", 1)

      log =
        capture_log(fn ->
          assert {:error, {[line: 1, column: 1], message}} = Ast.from(document)
          assert message =~ "parser crashed"
        end)

      assert log =~ "Spitfire crashed when parsing /path/to/file.ex"
      assert log =~ "no case clause matching"
    end

    @tag :capture_log
    test "fragment/2 with Document logs crash with path" do
      patch(Spitfire, :container_cursor_to_quoted, fn _fragment ->
        {:error, :crashed, %CaseClauseError{term: :"}"}, [{Spitfire, :parse, 2, []}]}
      end)

      document = Document.new("file:///path/to/file.ex", "some code\nmore", 1)
      position = Position.new(document, 1, 5)

      log =
        capture_log(fn ->
          assert {:error, {[line: 1, column: 1], message}} = Ast.fragment(document, position)
          assert message =~ "parser crashed"
        end)

      assert log =~ "Spitfire crashed when parsing /path/to/file.ex"
    end
  end

  defp ast(s) do
    case Ast.from(s) do
      {:ok, {:__block__, _, [node]}, _comments} -> node
      {:ok, node, _comments} -> node
    end
  end

  defp analyze(code) when is_binary(code) do
    document = Document.new("file:///file.ex", code, 0)
    Ast.analyze(document)
  end
end
