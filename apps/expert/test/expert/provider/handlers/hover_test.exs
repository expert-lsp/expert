defmodule Expert.Provider.Handlers.HoverTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.CodeSigil
  import Forge.Test.CursorSupport
  import Forge.Test.RangeSupport

  alias Expert.Document.Context
  alias Expert.EngineApi
  alias Expert.Integrations
  alias Expert.Protocol.Convert
  alias Expert.Provider.Handlers
  alias Expert.Search
  alias Expert.Search.Store
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.EngineApi.Messages
  alias Forge.Test.Fixtures
  alias GenLSP.Requests
  alias GenLSP.Structures

  require Messages

  @project_compile_timeout :timer.seconds(15)
  @project_index_timeout :timer.seconds(30)

  setup_all do
    project = Fixtures.project()

    start_supervised!({DynamicSupervisor, Expert.EngineBuild.DynamicSupervisor.options()})
    start_supervised!(Expert.EngineBuilds)
    start_supervised!({Forge.NodePortMapper, []})
    start_supervised!(Expert.Application.document_store_child_spec())
    start_supervised!({Expert.Project.Store, []})
    Expert.Project.Store.add_projects([project])
    start_supervised!({DynamicSupervisor, Expert.Project.DynamicSupervisor.options()})
    Expert.Configuration.new() |> Expert.Configuration.set()
    assert {:ok, _pid} = Expert.Project.Supervisor.ensure_node_started(project)

    :ok =
      EngineApi.register_listener(project, self(), [
        Messages.project_compiled(),
        Messages.project_index_ready()
      ])

    assert_receive Messages.project_compiled(), @project_compile_timeout
    assert_receive Messages.project_index_ready(project: ^project), @project_index_timeout

    {:ok, project: project}
  end

  setup do
    start_supervised!(Engine.ApplicationCache)
    :persistent_term.erase(Expert.Configuration)
    :ok
  end

  test "combines integration and generic hover documentation", %{project: project} do
    patch(Integrations, :hover, fn env ->
      [{"Integration documentation", hover_range(env.document, 1, 2, 1, 6)}]
    end)

    patch(EngineApi, :resolve_entity, {:error, :not_found})

    patch(EngineApi, :hover, fn _project, document, _position ->
      {:ok, "Generic documentation", hover_range(document, 1, 1, 1, 7)}
    end)

    assert {:ok, %Structures.Hover{contents: contents, range: range}} = hover(project, "|option")
    assert contents.kind == "markdown"
    assert contents.value =~ "Generic documentation"
    assert contents.value =~ "Integration documentation"
    assert contents.value =~ "---"
    assert range.start.character == 1
    assert range.end.character == 7
  end

  test "deduplicates identical integration and generic hover documentation", %{project: project} do
    patch(Integrations, :hover, fn env ->
      [{"Same documentation", hover_range(env.document, 1, 1, 1, 7)}]
    end)

    patch(EngineApi, :resolve_entity, {:error, :not_found})

    patch(EngineApi, :hover, fn _project, document, _position ->
      {:ok, "Same documentation", hover_range(document, 1, 1, 1, 7)}
    end)

    assert {:ok, %Structures.Hover{contents: %{value: "Same documentation"}}} =
             hover(project, "|option")
  end

  defp hover_range(document, start_line, start_character, end_line, end_character) do
    Forge.Document.Range.new(
      Position.new(document, start_line, start_character),
      Position.new(document, end_line, end_character)
    )
  end

  # compiles and writes beam files in the given project
  defp with_compiled_in(project, code, fun) do
    tmp_dir = Fixtures.file_path(project, "lib/tmp")

    tmp_path =
      tmp_dir
      |> Path.join("tmp_#{rand_hex(10)}.ex")

    File.mkdir_p!(tmp_dir)

    with_tmp_file(tmp_path, code, fn ->
      {:ok, compile_path} =
        Engine.Mix.in_project(project, fn _ ->
          Mix.Project.compile_path()
        end)

      {:ok, modules, _} =
        EngineApi.call(project, Kernel.ParallelCompiler, :compile_to_path, [
          [tmp_path],
          compile_path
        ])

      try do
        fun.()
      after
        for module <- modules do
          EngineApi.call(project, :code, :delete, [module])
          File.rm!(Path.join(compile_path, Atom.to_string(module) <> ".beam"))
        end
      end
    end)
  end

  defp rand_hex(n_bytes) do
    n_bytes
    |> :crypto.strong_rand_bytes()
    |> Base.hex_encode32()
  end

  defp with_tmp_file(file, content, fun) do
    File.write!(file, content)
    fun.()
  after
    File.rm_rf!(file)
  end

  describe "module hover" do
    test "shows docs with @moduledoc", %{project: project} do
      code = ~q[
        defmodule HoverWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """
        end
      ]

      hovered = "|HoverWithDoc"

      expected = """
      ```elixir
      HoverWithDoc
      ```

      ---

      **Kind:** _module_

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverWithDoc»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows with @moduledoc false", %{project: project} do
      code = ~q[
        defmodule HoverPrivate do
          @moduledoc false
        end
      ]

      hovered = "|HoverPrivate"

      expected = """
      ```elixir
      HoverPrivate
      ```

      ---

      **Kind:** _module_
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverPrivate»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows without @moduledoc", %{project: project} do
      code = ~q[
        defmodule HoverNoDocs do
        end
      ]

      hovered = "|HoverNoDocs"

      expected = """
      ```elixir
      HoverNoDocs
      ```

      ---

      **Kind:** _module_
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverNoDocs»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows deprecation reason with @moduledoc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule HoverDeprecated do
          @moduledoc deprecated: "Use HoverNewest instead"
        end
      ]

      hovered = "|HoverDeprecated"

      expected = """
      ```elixir
      HoverDeprecated
      ```

      ---

      **Kind:** _module_

      **This module is deprecated. Use HoverNewest instead.**
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverDeprecated»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows version info with @moduledoc since: ...", %{project: project} do
      code = ~q[
        defmodule HoverSince do
          @moduledoc since: "1.0.0"
        end
      ]

      hovered = "|HoverSince"

      expected = """
      ```elixir
      HoverSince
      ```

      ---

      **Kind:** _module_ (_since_ `1.0.0`)
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverSince»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    # Metadata for implemented behaviours is only recorded starting with v1.18.0
    if System.version() |> Version.match?(">= 1.18.0") do
      test "shows implemented behaviours with @behaviour and @impl", %{project: project} do
        code = ~q[
          defmodule HoverBehaviour do
            @type custom_type :: term()

            @callback foo(integer(), float()) :: custom_type
            @callback bar(term()) :: {:ok, custom_type}
          end

          defmodule HoverImplements do
            @behaviour HoverBehaviour

            @impl true
            def foo(integer, float), do: integer + float

            @impl true
            def bar(term), do: {:ok, term}
          end
        ]

        hovered = "|HoverImplements"

        expected = """
        ```elixir
        HoverImplements
        ```

        ---

        **Kind:** _module_

        **Implements:** `HoverBehaviour`
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverImplements»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end
    end
  end

  describe "behaviour hover" do
    test "shows docs with @moduledoc and one @callback", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."

          @type custom_type :: term()

          @callback foo(integer(), float()) :: custom_type
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      ---

      # Documentation

      This is a custom behaviour.

      ## Callback

      ```elixir
      @callback foo(integer(), float()) :: custom_type()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows docs with @moduledoc and multiple @callback", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."

          @type custom_type :: term()

          @callback foo(integer(), float()) :: custom_type
          @callback bar(term()) :: {:ok, custom_type}
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      ---

      # Documentation

      This is a custom behaviour.

      ## Callbacks

      ```elixir
      @callback bar(term()) :: {:ok, custom_type()}
      ```

      ```elixir
      @callback foo(integer(), float()) :: custom_type()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows callback docs with @doc and @callback", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."

          @type custom_type :: term()

          @doc """
          This is the doc for `foo/2`.
          """
          @callback foo(integer(), float()) :: custom_type

          @doc """
          This is the doc for `bar/1`.
          """
          @callback bar(term()) :: {:ok, custom_type}

          @callback baz(term()) :: :ok
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      ---

      # Documentation

      This is a custom behaviour.

      ## Callbacks

      ```elixir
      @callback bar(term()) :: {:ok, custom_type()}
      ```

      This is the doc for `bar/1`.

      ```elixir
      @callback baz(term()) :: :ok
      ```

      ```elixir
      @callback foo(integer(), float()) :: custom_type()
      ```

      This is the doc for `foo/2`.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows docs with @moduledoc and one @macrocallback", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."

          @type custom_type :: term()

          @macrocallback foo(custom_type) :: Macro.t()
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      ---

      # Documentation

      This is a custom behaviour.

      ## Callback

      ```elixir
      @macrocallback foo(custom_type()) :: Macro.t()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows docs with @moduledoc and multiple @macrocallback", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."

          @type custom_type :: term()

          @macrocallback foo(integer(), float()) :: Macro.t()
          @macrocallback bar(custom_type) :: Macro.t()
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      ---

      # Documentation

      This is a custom behaviour.

      ## Callbacks

      ```elixir
      @macrocallback bar(custom_type()) :: Macro.t()
      ```

      ```elixir
      @macrocallback foo(integer(), float()) :: Macro.t()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows macrocallback docs with @doc and @macrocallback", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."

          @type custom_type :: term()

          @doc """
          This is the doc for `foo/2`.
          """
          @macrocallback foo(integer(), float()) :: Macro.t()

          @doc """
          This is the doc for `bar/1`.
          """
          @macrocallback bar(custom_type) :: Macro.t()

          @macrocallback baz(term()) :: Macro.t()
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      ---

      # Documentation

      This is a custom behaviour.

      ## Callbacks

      ```elixir
      @macrocallback bar(custom_type()) :: Macro.t()
      ```

      This is the doc for `bar/1`.

      ```elixir
      @macrocallback baz(term()) :: Macro.t()
      ```

      ```elixir
      @macrocallback foo(integer(), float()) :: Macro.t()
      ```

      This is the doc for `foo/2`.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows deprecation reason with @moduledoc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."
          @moduledoc deprecated: "Use HoverProtocol instead"

          @type custom_type :: term()

          @callback foo(integer(), float()) :: custom_type
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_

      **This behaviour is deprecated. Use HoverProtocol instead.**

      ---

      # Documentation

      This is a custom behaviour.

      ## Callback

      ```elixir
      @callback foo(integer(), float()) :: custom_type()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows version info with @moduledoc since: ...", %{project: project} do
      code = ~q[
        defmodule HoverBehaviour do
          @moduledoc "This is a custom behaviour."
          @moduledoc since: "1.0.0"

          @type custom_type :: term()

          @callback foo(integer(), float()) :: custom_type
        end
      ]

      hovered = "|HoverBehaviour"

      expected = """
      ```elixir
      HoverBehaviour
      ```

      ---

      **Kind:** _behaviour_ (_since_ `1.0.0`)

      ---

      # Documentation

      This is a custom behaviour.

      ## Callback

      ```elixir
      @callback foo(integer(), float()) :: custom_type()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«HoverBehaviour»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end
  end

  # Metadata for implemented behaviours is only recorded starting with v1.18.0
  if System.version() |> Version.match?(">= 1.18.0") do
    describe "protocol hover" do
      test "shows docs with @moduledoc and one function definition", %{project: project} do
        code = ~q[
          defprotocol HoverProtocol do
            @moduledoc "This is a custom protocol."

            def foo(number1, number2)
          end
        ]

        hovered = "|HoverProtocol"

        expected = """
        ```elixir
        HoverProtocol
        ```

        ---

        **Kind:** _protocol_

        ---

        # Documentation

        This is a custom protocol.

        ## Function

        ```elixir
        def foo(number1, number2)
        ```
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverProtocol»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end

      test "shows docs with @moduledoc and multiple function definitions", %{project: project} do
        code = ~q[
          defprotocol HoverProtocol do
            @moduledoc "This is a custom protocol."

            @type custom_type :: term()

            @spec foo(integer(), integer()) :: custom_type
            @spec foo(float(), float()) :: custom_type
            def foo(number1, number2)

            @spec bar(number()) :: {:ok, custom_type} | :error
            def bar(number)

            def baz(term)
          end
        ]

        hovered = "|HoverProtocol"

        expected = """
        ```elixir
        HoverProtocol
        ```

        ---

        **Kind:** _protocol_

        ---

        # Documentation

        This is a custom protocol.

        ## Functions

        ```elixir
        @spec bar(number()) :: {:ok, custom_type()} | :error
        def bar(number)
        ```

        ```elixir
        def baz(term)
        ```

        ```elixir
        @spec foo(integer(), integer()) :: custom_type()
        @spec foo(float(), float()) :: custom_type()
        def foo(number1, number2)
        ```
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverProtocol»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end

      test "shows function docs with @doc and function definitions", %{project: project} do
        code = ~q[
          defprotocol HoverProtocol do
            @moduledoc "This is a custom protocol."

            @type custom_type :: term()

            @doc """
            This is the doc for `foo/2`.
            """
            @spec foo(integer(), integer()) :: custom_type
            @spec foo(float(), float()) :: custom_type
            def foo(number1, number2)

            @doc """
            This is the doc for `bar/1`.
            """
            @spec bar(number()) :: {:ok, custom_type} | :error
            def bar(number)

            def baz(term)
          end
        ]

        hovered = "|HoverProtocol"

        expected = """
        ```elixir
        HoverProtocol
        ```

        ---

        **Kind:** _protocol_

        ---

        # Documentation

        This is a custom protocol.

        ## Functions

        ```elixir
        @spec bar(number()) :: {:ok, custom_type()} | :error
        def bar(number)
        ```

        This is the doc for `bar/1`.

        ```elixir
        def baz(term)
        ```

        ```elixir
        @spec foo(integer(), integer()) :: custom_type()
        @spec foo(float(), float()) :: custom_type()
        def foo(number1, number2)
        ```

        This is the doc for `foo/2`.
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverProtocol»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end

      test "shows deprecation reason with @moduledoc deprecated: ...", %{project: project} do
        code = ~q[
          defprotocol HoverProtocol do
            @moduledoc "This is a custom protocol."
            @moduledoc deprecated: "Use HoverBehaviour instead"

            def foo(number1, number2)
          end
        ]

        hovered = "|HoverProtocol"

        expected = """
        ```elixir
        HoverProtocol
        ```

        ---

        **Kind:** _protocol_

        **This protocol is deprecated. Use HoverBehaviour instead.**

        ---

        # Documentation

        This is a custom protocol.

        ## Function

        ```elixir
        def foo(number1, number2)
        ```
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverProtocol»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end

      test "shows version info with @moduledoc since: ...", %{project: project} do
        code = ~q[
          defprotocol HoverProtocol do
            @moduledoc "This is a custom protocol."
            @moduledoc since: "1.0.0"

            def foo(number1, number2)
          end
        ]

        hovered = "|HoverProtocol"

        expected = """
        ```elixir
        HoverProtocol
        ```

        ---

        **Kind:** _protocol_ (_since_ `1.0.0`)

        ---

        # Documentation

        This is a custom protocol.

        ## Function

        ```elixir
        def foo(number1, number2)
        ```
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverProtocol»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end
    end

    describe "exception hover" do
      test "shows docs with @moduledoc", %{project: project} do
        code = ~q(
          defmodule HoverError do
            @moduledoc "This is a custom exception."

            defexception [:message]
          end
        )

        hovered = "|HoverError"

        expected = """
        ```elixir
        HoverError
        ```

        ---

        **Kind:** _exception_

        ---

        # Documentation

        This is a custom exception.
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverError»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end

      test "shows deprecation reason with @moduledoc deprecated: ...", %{project: project} do
        code = ~q(
          defmodule HoverException do
            @moduledoc "This is a custom exception."
            @moduledoc deprecated: "Use HoverError instead"

            defexception [:message]
          end
        )

        hovered = "|HoverException"

        expected = """
        ```elixir
        HoverException
        ```

        ---

        **Kind:** _exception_

        **This exception is deprecated. Use HoverError instead.**

        ---

        # Documentation

        This is a custom exception.
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverException»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end

      test "shows version info with @moduledoc since: ...", %{project: project} do
        code = ~q(
          defmodule HoverError do
            @moduledoc "This is a custom exception."
            @moduledoc since: "1.0.0"

            defexception [:message]
          end
        )

        hovered = "|HoverError"

        expected = """
        ```elixir
        HoverError
        ```

        ---

        **Kind:** _exception_ (_since_ `1.0.0`)

        ---

        # Documentation

        This is a custom exception.
        """

        with_compiled_in(project, code, fn ->
          assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
          assert result.contents.kind == "markdown"
          assert result.contents.value == expected
          assert "«HoverError»" = hovered |> strip_cursor() |> decorate(result.range)
        end)
      end
    end
  end

  describe "struct hover" do
    test "shows docs with @moduledoc and one type", %{project: project} do
      code = ~q[
        defmodule StructWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """

          defstruct foo: nil, bar: nil, baz: nil
          @type t :: %__MODULE__{
                  foo: String.t(),
                  bar: integer(),
                  baz: {boolean(), reference()}
                }
        end
      ]

      hovered = "%|StructWithDoc{}"

      expected = """
      ```elixir
      %StructWithDoc{}
      ```

      ---

      **Kind:** _struct_

      ---

      # Definition

      ```elixir
      @type t() :: %StructWithDoc{
              bar: integer(),
              baz: {boolean(), reference()},
              foo: String.t()
            }
      ```

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows docs with @moduledoc and multiple types", %{project: project} do
      code = ~q[
        defmodule StructWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """

          defstruct foo: nil
          @type t :: %__MODULE__{foo: String.t()}
          @type t(kind) :: %__MODULE__{foo: kind}
          @type t(kind1, kind2) :: %__MODULE__{foo: {kind1, kind2}}
        end
      ]

      hovered = "%|StructWithDoc{}"

      expected = """
      ```elixir
      %StructWithDoc{}
      ```

      ---

      **Kind:** _struct_

      ---

      # Definitions

      ```elixir
      @type t() :: %StructWithDoc{foo: String.t()}

      @type t(kind) :: %StructWithDoc{foo: kind}

      @type t(kind1, kind2) :: %StructWithDoc{foo: {kind1, kind2}}
      ```

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows docs with @moduledoc and without types", %{project: project} do
      code = ~q[
        defmodule StructWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """

          defstruct foo: nil
        end
      ]

      hovered = "%|StructWithDoc{}"

      expected = """
      ```elixir
      %StructWithDoc{}
      ```

      ---

      **Kind:** _struct_

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows definitions without @moduledoc but with types", %{project: project} do
      code = ~q[
        defmodule StructWithoutDoc do
          defstruct foo: nil, bar: nil, baz: nil
          @type t :: %__MODULE__{
                  foo: String.t(),
                  bar: integer(),
                  baz: {boolean(), reference()}
                }
        end
      ]

      hovered = "%|StructWithoutDoc{}"

      expected = """
      ```elixir
      %StructWithoutDoc{}
      ```

      ---

      **Kind:** _struct_

      ---

      # Definition

      ```elixir
      @type t() :: %StructWithoutDoc{
              bar: integer(),
              baz: {boolean(), reference()},
              foo: String.t()
            }
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithoutDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows no callback docs with @callback", %{project: project} do
      code = ~q[
        defmodule StructWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """

          defstruct foo: nil
          @type t :: %__MODULE__{foo: String.t()}
          @type t(kind) :: %__MODULE__{foo: kind}
          @type t(kind1, kind2) :: %__MODULE__{foo: {kind1, kind2}}
        end
      ]

      hovered = "%|StructWithDoc{}"

      expected = """
      ```elixir
      %StructWithDoc{}
      ```

      ---

      **Kind:** _struct_

      ---

      # Definitions

      ```elixir
      @type t() :: %StructWithDoc{foo: String.t()}

      @type t(kind) :: %StructWithDoc{foo: kind}

      @type t(kind1, kind2) :: %StructWithDoc{foo: {kind1, kind2}}
      ```

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows deprecation reason with @moduledoc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule StructWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """
          @moduledoc deprecated: "Use NewerStruct instead"

          defstruct foo: nil, bar: nil, baz: nil
          @type t :: %__MODULE__{
                  foo: String.t(),
                  bar: integer(),
                  baz: {boolean(), reference()}
                }
        end
      ]

      hovered = "%|StructWithDoc{}"

      expected = """
      ```elixir
      %StructWithDoc{}
      ```

      ---

      **Kind:** _struct_

      **This struct is deprecated. Use NewerStruct instead.**

      ---

      # Definition

      ```elixir
      @type t() :: %StructWithDoc{
              bar: integer(),
              baz: {boolean(), reference()},
              foo: String.t()
            }
      ```

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows version info with @moduledoc since: ...", %{project: project} do
      code = ~q[
        defmodule StructWithDoc do
          @moduledoc """
          This module has a moduledoc.
          """
          @moduledoc since: "1.0.0"

          defstruct foo: nil, bar: nil, baz: nil
          @type t :: %__MODULE__{
                  foo: String.t(),
                  bar: integer(),
                  baz: {boolean(), reference()}
                }
        end
      ]

      hovered = "%|StructWithDoc{}"

      expected = """
      ```elixir
      %StructWithDoc{}
      ```

      ---

      **Kind:** _struct_ (_since_ `1.0.0`)

      ---

      # Definition

      ```elixir
      @type t() :: %StructWithDoc{
              bar: integer(),
              baz: {boolean(), reference()},
              foo: String.t()
            }
      ```

      ---

      # Documentation

      This module has a moduledoc.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "%«StructWithDoc»{}" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end
  end

  describe "function hover" do
    test "shows docs with @doc and @spec", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @doc """
          This function has docs.
          """
          @spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y
        end
      ]

      hovered = "CallHover.|my_fun(1, 2)"

      expected = """
      ```elixir
      CallHover.my_fun(x, y)
      ```

      ---

      **Kind:** _function_

      ---

      # Spec

      ```elixir
      @spec my_fun(integer(), integer()) :: integer()
      ```

      ---

      # Documentation

      This function has docs.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»(1, 2)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows specs with multiple @spec", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @spec my_fun(integer(), integer()) :: integer()
          @spec my_fun(float(), float()) :: float()
          def my_fun(x, y), do: x + y
        end
      ]

      hovered = "CallHover.|my_fun(1, 2)"

      expected = """
      ```elixir
      CallHover.my_fun(x, y)
      ```

      ---

      **Kind:** _function_

      ---

      # Specs

      ```elixir
      @spec my_fun(integer(), integer()) :: integer()
      @spec my_fun(float(), float()) :: float()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»(1, 2)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows multiple definitions with multiple arities and @spec", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @spec my_fun(integer()) :: integer()
          def my_fun(x), do: x + 1

          @spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y

          @spec my_fun(integer(), integer(), integer()) :: integer()
          def my_fun(x, y, z), do: x + y + z
        end
      ]

      hovered = "CallHover.|my_fun(1, 2)"

      expected = """
      ```elixir
      CallHover.my_fun(x, y)
      ```

      ---

      **Kind:** _function_

      ---

      # Spec

      ```elixir
      @spec my_fun(integer(), integer()) :: integer()
      ```

      ---

      ```elixir
      CallHover.my_fun(x, y, z)
      ```

      ---

      **Kind:** _function_

      ---

      # Spec

      ```elixir
      @spec my_fun(integer(), integer(), integer()) :: integer()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»(1, 2)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows without parens", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @doc "Function doc"
          def my_fun(x), do: x + 1
        end
      ]

      hovered = "CallHover.|my_fun"

      expected = """
      ```elixir
      CallHover.my_fun(x)
      ```

      ---

      **Kind:** _function_

      ---

      # Documentation

      Function doc
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows soft deprecation reason with @doc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @doc """
          This function has docs.
          """
          @doc deprecated: "Use your_fun/2 instead"
          @spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y
        end
      ]

      hovered = "CallHover.|my_fun(1, 2)"

      expected = """
      ```elixir
      CallHover.my_fun(x, y)
      ```

      ---

      **Kind:** _function_

      **This function is deprecated. Use your_fun/2 instead.**

      ---

      # Spec

      ```elixir
      @spec my_fun(integer(), integer()) :: integer()
      ```

      ---

      # Documentation

      This function has docs.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»(1, 2)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows hard deprecation reason with @deprecated ...", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @doc """
          This function has docs.
          """
          @deprecated "Use your_fun/2 instead"
          @spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y
        end
      ]

      hovered = "CallHover.|my_fun(1, 2)"

      expected = """
      ```elixir
      CallHover.my_fun(x, y)
      ```

      ---

      **Kind:** _function_

      **This function is deprecated. Use your_fun/2 instead.**

      ---

      # Spec

      ```elixir
      @spec my_fun(integer(), integer()) :: integer()
      ```

      ---

      # Documentation

      This function has docs.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»(1, 2)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows version info with @doc since: ...", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @doc """
          This function has docs.
          """
          @doc since: "1.0.0"
          @spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y
        end
      ]

      hovered = "CallHover.|my_fun(1, 2)"

      expected = """
      ```elixir
      CallHover.my_fun(x, y)
      ```

      ---

      **Kind:** _function_ (_since_ `1.0.0`)

      ---

      # Spec

      ```elixir
      @spec my_fun(integer(), integer()) :: integer()
      ```

      ---

      # Documentation

      This function has docs.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«CallHover.my_fun»(1, 2)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows spec for private with @spec", %{project: project} do
      code = ~q[
        defmodule CallHover do
          @spec my_fun(integer()) :: integer()
          defp my_fun(x), do: x + 1

          def my_other_fun(x, y), do: my_fun(x) + my_fun(y)
        end
      ]

      hovered = ~q[
        defmodule CallHover do
          @spec my_fun(integer()) :: integer()
          defp my_fun(x), do: x + 1

          def my_other_fun(x, y), do: |my_fun(x) + my_fun(y)
        end
      ]

      expected = """
      ```elixir
      CallHover.my_fun(arg1)
      ```

      ---

      **Kind:** _function_

      ---

      # Spec

      ```elixir
      @spec my_fun(integer()) :: integer()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "def my_other_fun(x, y), do: «my_fun»(x) + my_fun(y)" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows docs for delegated from the original module", %{project: project} do
      code = ~Q[
        defmodule DelegateHover.MyDefinition do
          @doc "Greets the given name."
          def greet(name), do: "Hello, #{name}!"
        end

        defmodule DelegateHover.UsesDelegation do
          defdelegate greet(name), to: DelegateHover.MyDefinition
        end
      ]

      hovered = ~s'DelegateHover.UsesDelegation.|greet("world")'

      expected = """
      ```elixir
      DelegateHover.MyDefinition.greet(name)
      ```

      ---

      **Kind:** _function_

      ---

      # Documentation

      Greets the given name.
      """

      with_compiled_and_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert ~s'«DelegateHover.UsesDelegation.greet»("world")' =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "does not crash for delegated from unloaded module", %{project: project} do
      code = ~q[
        defmodule ModA do
          def test do
            ModB.func1()
          end
        end

        defmodule ModB do
          defdelegate func1, to: ModC
        end

        defmodule ModC do
          @doc """
          This is the original implementation
          """
          def func1, do: :ok
        end
      ]

      hovered = "ModB.|func1()"

      expected = """
      ```elixir
      ModC.func1()
      ```

      ---

      **Kind:** _function_

      ---

      # Documentation

      This is the original implementation
      """

      with_compiled_and_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«ModB.func1»()" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "splits to two lines if the signature is too long", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongModuleName.CallHover do
          def very_very_very_long_fun(_with, _many, _args) do
          end
        end
      ]

      hovered = ~q[
        alias VeryVeryVeryLongModuleName.CallHover
        CallHover.|very_very_very_long_fun(1, 2, 3)
      ]

      expected = """
      ```elixir
      VeryVeryVeryLongModuleName.CallHover

      CallHover.very_very_very_long_fun(with, many, args)
      ```

      ---

      **Kind:** _function_
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "«CallHover.very_very_very_long_fun»(1, 2, 3)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "does not split the signature if module name cannot be shortened", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongCallHover do
          def very_very_very_long_fun(_with, _many, _args) do
          end
        end
      ]

      hovered = ~q[
        VeryVeryVeryLongCallHover.|very_very_very_long_fun(1, 2, 3)
      ]

      expected = """
      ```elixir
      VeryVeryVeryLongCallHover.very_very_very_long_fun(with, many, args)
      ```

      ---

      **Kind:** _function_
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "«VeryVeryVeryLongCallHover.very_very_very_long_fun»(1, 2, 3)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end
  end

  describe "macro hover" do
    test "shows docs with @doc and @spec", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @doc """
          This is a macro.
          """
          @spec my_macro(expr) :: {:ok, expr} when expr: term()
          defmacro my_macro(expr) do
            {:ok, expr}
          end
        end
      ]

      hovered = "MacroHover.|my_macro(:foo)"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_

      ---

      # Spec

      ```elixir
      @spec my_macro(expr) :: {:ok, expr} when expr: term()
      ```

      ---

      # Documentation

      This is a macro.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows specs with multiple @spec", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @spec my_macro(atom()) :: {:ok, atom()}
          @spec my_macro(String.t()) :: {:ok, String.t()}
          defmacro my_macro(expr) do
            {:ok, expr}
          end
        end
      ]

      hovered = "MacroHover.|my_macro(:foo)"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_

      ---

      # Specs

      ```elixir
      @spec my_macro(atom()) :: {:ok, atom()}
      @spec my_macro(String.t()) :: {:ok, String.t()}
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows multiple definitions with multiple arities and @spec", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @spec my_macro(expr) :: {:ok, :atom, expr} when expr: term()
          defmacro my_macro(expr) do
            {:ok, :atom, expr}
          end

          @spec my_macro(expr1, expr2) :: {:ok, expr2, expr1}
                when expr1: expr, expr2: expr, expr: term()
          defmacro my_macro(expr1, expr2) do
            {:ok, expr2, expr1}
          end

          @spec my_macro(expr1, expr2, expr3) :: {expr3, expr2, expr1}
                when expr1: expr, expr2: expr, expr3: expr, expr: term()
          defmacro my_macro(expr1, expr2, expr3) do
            {expr3, expr2, expr1}
          end
        end
      ]

      hovered = "MacroHover.|my_macro(:foo)"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_

      ---

      # Spec

      ```elixir
      @spec my_macro(expr) :: {:ok, :atom, expr} when expr: term()
      ```

      ---

      ```elixir
      MacroHover.my_macro(expr1, expr2)
      ```

      ---

      **Kind:** _macro_

      ---

      # Spec

      ```elixir
      @spec my_macro(expr1, expr2) :: {:ok, expr2, expr1}
      when expr1: expr, expr2: expr, expr: term()
      ```

      ---

      ```elixir
      MacroHover.my_macro(expr1, expr2, expr3)
      ```

      ---

      **Kind:** _macro_

      ---

      # Spec

      ```elixir
      @spec my_macro(expr1, expr2, expr3) :: {expr3, expr2, expr1}
      when expr1: expr, expr2: expr, expr3: expr, expr: term()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows without parens", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @doc """
          This is a macro.
          """
          defmacro my_macro(expr) do
            {:ok, expr}
          end
        end
      ]

      hovered = "MacroHover.|my_macro"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_

      ---

      # Documentation

      This is a macro.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows soft deprecation reason with @doc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @doc """
          This is a macro.
          """
          @doc deprecated: "Use your_macro/1 instead"
          defmacro my_macro(expr) do
            {:ok, expr}
          end
        end
      ]

      hovered = "MacroHover.|my_macro(:foo)"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_

      **This macro is deprecated. Use your_macro/1 instead.**

      ---

      # Documentation

      This is a macro.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows hard deprecation reason with @deprecated ...", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @doc """
          This is a macro.
          """
          @deprecated "Use your_macro/1 instead"
          defmacro my_macro(expr) do
            {:ok, expr}
          end
        end
      ]

      hovered = "MacroHover.|my_macro(:foo)"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_

      **This macro is deprecated. Use your_macro/1 instead.**

      ---

      # Documentation

      This is a macro.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows version info with @doc since: ...", %{project: project} do
      code = ~q[
        defmodule MacroHover do
          @doc """
          This is a macro.
          """
          @doc since: "1.0.0"
          defmacro my_macro(expr) do
            {:ok, expr}
          end
        end
      ]

      hovered = "MacroHover.|my_macro(:foo)"

      expected = """
      ```elixir
      MacroHover.my_macro(expr)
      ```

      ---

      **Kind:** _macro_ (_since_ `1.0.0`)

      ---

      # Documentation

      This is a macro.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«MacroHover.my_macro»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end
  end

  describe "guard hover" do
    test "shows docs with @doc and @spec", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @doc """
          This is a guard.
          """
          @spec my_guard(term()) :: boolean()
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3
        end
      ]

      hovered = "GuardHover.|my_guard(:foo)"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_

      ---

      # Spec

      ```elixir
      @spec my_guard(term()) :: boolean()
      ```

      ---

      # Documentation

      This is a guard.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows specs with multiple @spec", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @spec my_guard({term, term, term}) :: true
          @spec my_guard(other) :: false when other: term()
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3
        end
      ]

      hovered = "GuardHover.|my_guard(:foo)"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_

      ---

      # Specs

      ```elixir
      @spec my_guard({term(), term(), term()}) :: true
      @spec my_guard(other) :: false when other: term()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows multiple definitions with multiple arities and @spec", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @spec my_guard(term()) :: boolean()
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3

          @spec my_guard(term(), non_neg_integer()) :: boolean()
          defguard my_guard(expr, size) when is_tuple(expr) and tuple_size(expr) == size

          @spec my_guard(term(), term(), non_neg_integer()) :: boolean()
          defguard my_guard(expr1, expr2, size)
                   when is_tuple(expr1) and is_tuple(expr2) and
                          tuple_size(expr1) == size and tuple_size(expr2) == size - 1
        end
      ]

      hovered = "GuardHover.|my_guard(:foo)"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_

      ---

      # Spec

      ```elixir
      @spec my_guard(term()) :: boolean()
      ```

      ---

      ```elixir
      GuardHover.my_guard(expr, size)
      ```

      ---

      **Kind:** _guard_

      ---

      # Spec

      ```elixir
      @spec my_guard(term(), non_neg_integer()) :: boolean()
      ```

      ---

      ```elixir
      GuardHover.my_guard(expr1, expr2, size)
      ```

      ---

      **Kind:** _guard_

      ---

      # Spec

      ```elixir
      @spec my_guard(term(), term(), non_neg_integer()) :: boolean()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows without parens", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @doc """
          This is a guard.
          """
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3
        end
      ]

      hovered = "GuardHover.|my_guard"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_

      ---

      # Documentation

      This is a guard.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows soft deprecation reason with @doc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @doc """
          This is a guard.
          """
          @doc deprecated: "Use your_guard/1 instead"
          @spec my_guard(term()) :: boolean()
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3
        end
      ]

      hovered = "GuardHover.|my_guard(:foo)"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_

      **This guard is deprecated. Use your_guard/1 instead.**

      ---

      # Spec

      ```elixir
      @spec my_guard(term()) :: boolean()
      ```

      ---

      # Documentation

      This is a guard.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows hard deprecation reason with @deprecated ...", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @doc """
          This is a guard.
          """
          @deprecated "Use your_guard/1 instead"
          @spec my_guard(term()) :: boolean()
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3
        end
      ]

      hovered = "GuardHover.|my_guard(:foo)"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_

      **This guard is deprecated. Use your_guard/1 instead.**

      ---

      # Spec

      ```elixir
      @spec my_guard(term()) :: boolean()
      ```

      ---

      # Documentation

      This is a guard.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows version info with @doc since: ...", %{project: project} do
      code = ~q[
        defmodule GuardHover do
          @doc """
          This is a guard.
          """
          @doc since: "1.0.0"
          @spec my_guard(term()) :: boolean()
          defguard my_guard(expr) when is_tuple(expr) and tuple_size(expr) == 3
        end
      ]

      hovered = "GuardHover.|my_guard(:foo)"

      expected = """
      ```elixir
      GuardHover.my_guard(expr)
      ```

      ---

      **Kind:** _guard_ (_since_ `1.0.0`)

      ---

      # Spec

      ```elixir
      @spec my_guard(term()) :: boolean()
      ```

      ---

      # Documentation

      This is a guard.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«GuardHover.my_guard»(:foo)" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end
  end

  describe "type hover" do
    test "shows docs with @typedoc", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @typedoc """
          This type has docs.
          """
          @type my_type() :: integer()
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type()"

      expected = """
      ```elixir
      TypeHover.my_type()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type my_type() :: integer()
      ```

      ---

      # Documentation

      This type has docs.
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «TypeHover.my_type»()" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows definition without @typedoc", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @type my_type() :: integer()
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type()"

      expected = """
      ```elixir
      TypeHover.my_type()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type my_type() :: integer()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «TypeHover.my_type»()" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows deprecation reason with @typedoc deprecated: ...", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @typedoc deprecated: "The foo field is deprecated"
          @type foo() :: nil | integer()
          @type bar() :: nil | float()
        end
      ]

      hovered = ~q[
        @type t :: %__MODULE__{
                foo: TypeHover.|foo(),
                bar: TypeHover.bar()
              }
      ]

      expected = """
      ```elixir
      TypeHover.foo()
      ```

      ---

      **Kind:** _type_

      **This type is deprecated. The foo field is deprecated.**

      ---

      # Definition

      ```elixir
      @type foo() :: nil | integer()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "foo: «TypeHover.foo»()," =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows version info with @typedoc since: ...", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @typedoc since: "1.0.0"
          @type my_type() :: integer()
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type()"

      expected = """
      ```elixir
      TypeHover.my_type()
      ```

      ---

      **Kind:** _type_ (_since_ `1.0.0`)

      ---

      # Definition

      ```elixir
      @type my_type() :: integer()
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «TypeHover.my_type»()" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows definition with var", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @type my_type(var) :: {integer(), var}
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type(:foo)"

      expected = """
      ```elixir
      TypeHover.my_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type my_type(var) :: {integer(), var}
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «TypeHover.my_type»(:foo)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows multiple definitions with multiple arities", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @type my_type() :: integer()
          @type my_type(var) :: {integer(), var}
          @type my_type(var1, var2) :: {integer(), var1, var2}
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type()"

      expected = """
      ```elixir
      TypeHover.my_type()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type my_type() :: integer()
      ```

      ---

      ```elixir
      TypeHover.my_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type my_type(var) :: {integer(), var}
      ```

      ---

      ```elixir
      TypeHover.my_type(var1, var2)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type my_type(var1, var2) :: {integer(), var1, var2}
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «TypeHover.my_type»()" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "only shows opaque call definition with var", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @opaque my_type(var) :: {integer(), var}
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type(:foo)"

      expected = """
      ```elixir
      TypeHover.my_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @opaque my_type(var)
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «TypeHover.my_type»(:foo)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "does not show private used outside defining module", %{project: project} do
      code = ~q[
        defmodule TypeHover do
          @typep my_type() :: integer()
          @type other() :: my_type()
        end
      ]

      hovered = "@type foo :: TypeHover.|my_type()"

      with_compiled_in(project, code, fn ->
        assert {:ok, nil} = hover(project, hovered)
      end)
    end

    test "splits to two lines if the signature is too long", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongModuleName.TypeHover do
          @opaque very_very_very_long_type(var) :: {integer(), var}
        end
      ]

      hovered =
        "@type foo :: VeryVeryVeryLongModuleName.TypeHover.|very_very_very_long_type(:foo)"

      expected = """
      ```elixir
      VeryVeryVeryLongModuleName.TypeHover

      TypeHover.very_very_very_long_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @opaque very_very_very_long_type(var)
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «VeryVeryVeryLongModuleName.TypeHover.very_very_very_long_type»(:foo)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "does not split the signature if module name cannot be shortened", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongTypeHover do
          @opaque very_very_very_long_type(var) :: {integer(), var}
        end
      ]

      hovered = "@type foo :: VeryVeryVeryLongTypeHover.|very_very_very_long_type(:foo)"

      expected = """
      ```elixir
      VeryVeryVeryLongTypeHover.very_very_very_long_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @opaque very_very_very_long_type(var)
      ```
      """

      with_compiled_in(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type foo :: «VeryVeryVeryLongTypeHover.very_very_very_long_type»(:foo)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end
  end

  describe "module attribute hover" do
    test "shows definition", %{project: project} do
      code = ~q[
        defmodule AttrHover do
          @my_attr "hello"

          def foo, do: @my_attr
        end
      ]

      hovered = ~q[
        defmodule AttrHover do
          @my_attr "hello"

          def foo, do: |@my_attr
        end
      ]

      expected = """
      ```elixir
      @my_attr "hello"
      ```

      ---

      **Kind:** _module attribute_
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "def foo, do: «@my_attr»" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows multiline definition", %{project: project} do
      code = ~q(
        defmodule AttrHover do
          @config [
            name: "test",
            value: 42
          ]

          def get_config, do: @config
        end
      )

      hovered = ~q(
        defmodule AttrHover do
          @config [
            name: "test",
            value: 42
          ]

          def get_config, do: |@config
        end
      )

      expected = """
      ```elixir
      @config [
          name: "test",
          value: 42
        ]
      ```

      ---

      **Kind:** _module attribute_
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "def get_config, do: «@config»" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows fallback when no definition is found", %{project: project} do
      code = ~q[
        defmodule AttrHoverFallback do
          def foo, do: @unknown_attr
        end
      ]

      hovered = ~q[
        defmodule AttrHoverFallback do
          def foo, do: |@unknown_attr
        end
      ]

      expected = """
      ```elixir
      @unknown_attr
      ```

      ---

      **Kind:** _module attribute_
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "def foo, do: «@unknown_attr»" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows reserved definition from ElixirSense fallback", %{project: project} do
      code = ~q[
        defmodule ReservedAttrHover do
          @spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y
        end
      ]

      hovered = ~q[
        defmodule ReservedAttrHover do
          |@spec my_fun(integer(), integer()) :: integer()
          def my_fun(x, y), do: x + y
        end
      ]

      expected = """
      ```elixir
      @spec
      ```

      ---

      **Kind:** _module attribute_

      ---

      # Documentation

      Provides a specification for a function.
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "«@spec» my_fun(integer(), integer()) :: integer()" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end
  end

  describe "variable hover" do
    test "shows basic information", %{project: project} do
      code = ~q[
        defmodule VariableHover do
          def fun(var), do: var
        end
      ]

      hovered = ~q[
        defmodule VariableHover do
          def fun(|var), do: var
        end
      ]

      expected = """
      ```elixir
      var
      ```

      ---

      **Kind:** _variable_
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "def fun(«var»), do: var" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end
  end

  describe "reserved keyword hover" do
    test "shows docs for it", %{project: project} do
      code = ~q[
        defmodule KeywordHover do
          def fun(), do: nil
        end
      ]

      hovered = ~q[
        defmodule KeywordHover do
          def fun(), do: |nil
        end
      ]

      expected = """
      ```elixir
      nil
      ```

      ---

      **Kind:** _reserved keyword_

      ---

      # Documentation

      nil value atom
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "def fun(), do: «nil»" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end
  end

  describe "uncompiled hover" do
    test "shows docs for module with @moduledoc defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledModuleHover do
          @moduledoc "Greets people."
        end

        UncompiledModuleHover
      ]

      hovered = ~q[
        defmodule UncompiledModuleHover do
          @moduledoc "Greets people."
        end

        |UncompiledModuleHover
      ]

      expected = """
      ```elixir
      UncompiledModuleHover
      ```

      ---

      **Kind:** _module_

      ---

      # Documentation

      Greets people.
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected
        assert "«UncompiledModuleHover»" = hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows function docs with @doc and @spec defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledCallHover do
          @doc "Says hi."
          @spec hello(String.t()) :: String.t()
          def hello(name), do: "hi " <> name
        end

        UncompiledCallHover.hello("x")
      ]

      hovered = ~q[
        defmodule UncompiledCallHover do
          @doc "Says hi."
          @spec hello(String.t()) :: String.t()
          def hello(name), do: "hi " <> name
        end

        UncompiledCallHover.|hello("x")
      ]

      expected = """
      ```elixir
      UncompiledCallHover.hello(name)
      ```

      ---

      **Kind:** _function_

      ---

      # Spec

      ```elixir
      @spec hello(String.t()) :: String.t()
      ```

      ---

      # Documentation

      Says hi.
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert ~s'«UncompiledCallHover.hello»("x")' =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows macro docs with @doc and @spec defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledCallHover do
          @doc "Says hi."
          @spec hello(String.t()) :: String.t()
          defmacro hello(name), do: "hi " <> name
        end

        require UncompiledCallHover
        UncompiledCallHover.hello("x")
      ]

      hovered = ~q[
        defmodule UncompiledCallHover do
          @doc "Says hi."
          @spec hello(String.t()) :: String.t()
          defmacro hello(name), do: "hi " <> name
        end

        require UncompiledCallHover
        UncompiledCallHover.|hello("x")
      ]

      expected = """
      ```elixir
      UncompiledCallHover.hello(name)
      ```

      ---

      **Kind:** _macro_

      ---

      # Spec

      ```elixir
      @spec hello(String.t()) :: String.t()
      ```

      ---

      # Documentation

      Says hi.
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert ~s'«UncompiledCallHover.hello»("x")' =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows guard docs with @doc and @spec defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledCallHover do
          @doc "Checks if term is someone we can say hi to."
          @spec is_name(term()) :: boolean()
          defguard is_name(term) when is_binary(term)
        end

        require UncompiledCallHover
        UncompiledCallHover.is_name("x")
      ]

      hovered = ~q[
        defmodule UncompiledCallHover do
          @doc "Checks if term is someone we can say hi to."
          @spec is_name(term()) :: boolean()
          defguard is_name(term) when is_binary(term)
        end

        require UncompiledCallHover
        UncompiledCallHover.|is_name("x")
      ]

      expected = """
      ```elixir
      UncompiledCallHover.is_name(term)
      ```

      ---

      **Kind:** _guard_

      ---

      # Spec

      ```elixir
      @spec is_name(term()) :: boolean()
      ```

      ---

      # Documentation

      Checks if term is someone we can say hi to.
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert ~s'«UncompiledCallHover.is_name»("x")' =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "shows type docs with @typedoc defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledTypeHover do
          @typedoc "A greeting."
          @type greeting() :: String.t()

          @spec hello(String.t()) :: greeting
          def hello(name), do: "hi " <> name
        end
      ]

      hovered = ~q[
        defmodule UncompiledTypeHover do
          @typedoc "A greeting."
          @type greeting() :: String.t()

          @spec hello(String.t()) :: |greeting
          def hello(name), do: "hi " <> name
        end
      ]

      expected = """
      ```elixir
      UncompiledTypeHover.greeting()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type greeting() :: String.t()
      ```

      ---

      # Documentation

      A greeting.
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@spec hello(String.t()) :: «greeting»" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows type docs for basic type used in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledTypeHover do
          @spec hello(binary) :: binary
          def hello(name), do: "hi " <> name
        end
      ]

      hovered = ~q[
        defmodule UncompiledTypeHover do
          @spec hello(binary) :: |binary
          def hello(name), do: "hi " <> name
        end
      ]

      expected = """
      ```elixir
      binary()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type binary() :: <<_::_*8>>
      ```

      ---

      # Documentation

      A blob of binary data
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@spec hello(binary) :: «binary»" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows private type defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledTypeHover do
          @typep my_type() :: integer()
          @type other() :: my_type()
        end
      ]

      hovered = ~q[
        defmodule UncompiledTypeHover do
          @typep my_type() :: integer()
          @type other() :: |my_type()
        end
      ]

      expected = """
      ```elixir
      UncompiledTypeHover.my_type()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @typep my_type() :: integer()
      ```
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type other() :: «my_type»()" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "shows opaque type defined in the document", %{project: project} do
      code = ~q[
        defmodule UncompiledTypeHover do
          @opaque my_type() :: integer()
          @type other() :: my_type()
        end
      ]

      hovered = ~q[
        defmodule UncompiledTypeHover do
          @opaque my_type() :: integer()
          @type other() :: |my_type()
        end
      ]

      expected = """
      ```elixir
      UncompiledTypeHover.my_type()
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @opaque my_type()
      ```
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@type other() :: «my_type»()" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "splits to two lines if the call signature is too long", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongModuleName.UncompiledCallHover do
          def very_very_very_long_fun(_with, _many, _args) do
          end
        end

        VeryVeryVeryLongModuleName.UncompiledCallHover.very_very_very_long_fun(1, 2, 3)
      ]

      hovered = ~q[
        defmodule VeryVeryVeryLongModuleName.UncompiledCallHover do
          def very_very_very_long_fun(_with, _many, _args) do
          end
        end

        VeryVeryVeryLongModuleName.UncompiledCallHover.|very_very_very_long_fun(1, 2, 3)
      ]

      expected = """
      ```elixir
      VeryVeryVeryLongModuleName.UncompiledCallHover

      UncompiledCallHover.very_very_very_long_fun(_with, _many, _args)
      ```

      ---

      **Kind:** _function_
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "«VeryVeryVeryLongModuleName.UncompiledCallHover.very_very_very_long_fun»(1, 2, 3)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "does not split call signature if module name cannot be shortened", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongUncompiledCallHover do
          def very_very_very_long_fun(_with, _many, _args) do
          end
        end

        VeryVeryVeryLongUncompiledCallHover.very_very_very_long_fun(1, 2, 3)
      ]

      hovered = ~q[
        defmodule VeryVeryVeryLongUncompiledCallHover do
          def very_very_very_long_fun(_with, _many, _args) do
          end
        end

        VeryVeryVeryLongUncompiledCallHover.|very_very_very_long_fun(1, 2, 3)
      ]

      expected = """
      ```elixir
      VeryVeryVeryLongUncompiledCallHover.very_very_very_long_fun(_with, _many, _args)
      ```

      ---

      **Kind:** _function_
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "«VeryVeryVeryLongUncompiledCallHover.very_very_very_long_fun»(1, 2, 3)" =
                 hovered |> strip_cursor() |> decorate(result.range)
      end)
    end

    test "splits to two lines if the type signature is too long", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongModuleName.UncompiledTypeHover do
          @type very_very_very_long_type(var) :: {integer(), var}

          @spec fun() :: very_very_very_long_type(nil)
          def fun(), do: {0, nil}
        end
      ]

      hovered = ~q[
        defmodule VeryVeryVeryLongModuleName.UncompiledTypeHover do
          @type very_very_very_long_type(var) :: {integer(), var}

          @spec fun() :: |very_very_very_long_type(nil)
          def fun(), do: {0, nil}
        end
      ]

      expected = """
      ```elixir
      VeryVeryVeryLongModuleName.UncompiledTypeHover

      UncompiledTypeHover.very_very_very_long_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type very_very_very_long_type(var) :: {integer(), var}
      ```
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@spec fun() :: «very_very_very_long_type»(nil)" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "does not split type signature if module name cannot be shortened", %{project: project} do
      code = ~q[
        defmodule VeryVeryVeryLongUncompiledTypeHover do
          @type very_very_very_long_type(var) :: {integer(), var}

          @spec fun() :: very_very_very_long_type(nil)
          def fun(), do: {0, nil}
        end
      ]

      hovered = ~q[
        defmodule VeryVeryVeryLongUncompiledTypeHover do
          @type very_very_very_long_type(var) :: {integer(), var}

          @spec fun() :: |very_very_very_long_type(nil)
          def fun(), do: {0, nil}
        end
      ]

      expected = """
      ```elixir
      VeryVeryVeryLongUncompiledTypeHover.very_very_very_long_type(var)
      ```

      ---

      **Kind:** _type_

      ---

      # Definition

      ```elixir
      @type very_very_very_long_type(var) :: {integer(), var}
      ```
      """

      with_indexed(project, code, fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)
        assert result.contents.kind == "markdown"
        assert result.contents.value == expected

        assert "@spec fun() :: «very_very_very_long_type»(nil)" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end
  end

  describe "string hover" do
    test "returns nil inside a plain value", %{project: project} do
      hovered = ~q[
        defmodule StringHover do
          def foo do
            "hello {Str|ing}"
          end
        end
      ]

      assert {:ok, nil} = hover(project, hovered)
    end

    test "returns a result inside interpolation", %{project: project} do
      hovered = ~Q[
        defmodule StringHover do
          def foo do
            "hello #{Str|ing}"
          end
        end
      ]

      assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

      assert ~S'"hello #{«String»}"' =
               hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
    end
  end

  describe "sigil hover" do
    test "returns nil inside a plain value when using a lowercase sigil", %{project: project} do
      hovered = ~q[
        defmodule SigilHover do
          def foo do
            ~s(hello {Str|ing})
          end
        end
      ]

      assert {:ok, nil} = hover(project, hovered)
    end

    test "returns nil inside a plain value when using heredocs", %{project: project} do
      hovered = ~q[
        defmodule SigilHover do
          def foo do
            ~s"""
            hello {Str|ing}
            """
          end
        end
      ]

      assert {:ok, nil} = hover(project, hovered)
    end

    test "returns nil inside a plain value when using an uppercase sigil", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def foo do
            ~S(hello #{Str|ing})
          end
        end
      ]

      assert {:ok, nil} = hover(project, hovered)
    end

    test "returns nil inside a plain value when using a multi-letter sigil", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def sigil_SIGIL(string, _opts), do: string

          def foo do
            ~SIGIL(hello #{Str|ing})
          end
        end
      ]

      assert {:ok, nil} = hover(project, hovered)
    end

    test "returns a result inside interpolation when using a lowercase sigil", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def foo do
            ~s(hello #{Str|ing})
          end
        end
      ]

      assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

      assert ~S"~s(hello #{«String»})" =
               hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
    end

    test "returns a result inside interpolation when using heredocs", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def foo do
            ~s"""
            hello #{Str|ing}
            """
          end
        end
      ]

      assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

      assert ~S"hello #{«String»}" =
               hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
    end

    test "returns a result for a lowercase sigil", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def foo do
            ~|s(hello #{String})
          end
        end
      ]

      assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

      assert ~S"«~s»(hello #{String})" =
               hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
    end

    test "returns a result for an uppercase sigil", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def foo do
            ~|S(hello #{String})
          end
        end
      ]

      assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

      assert ~S"«~S»(hello #{String})" =
               hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
    end

    test "returns a result for a multi-letter sigil", %{project: project} do
      hovered = ~Q[
        defmodule SigilHover do
          def sigil_SIGIL(string, _opts), do: string

          def foo do
            ~|SIGIL(hello #{String})
          end
        end
      ]

      with_compiled_in(project, strip_cursor(hovered), fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

        assert ~S"«~SIGIL»(hello #{String})" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end

    test "does not recognise multi-letter sigil as a module of the same name", %{project: project} do
      hovered = ~Q[
        defmodule SIGIL do
        end
        defmodule SigilHover do
          def sigil_SIGIL(string, _opts), do: string

          def foo do
            ~|SIGIL(hello #{String})
          end
        end
      ]

      with_compiled_in(project, strip_cursor(hovered), fn ->
        assert {:ok, %Structures.Hover{} = result} = hover(project, hovered)

        assert ~S"«~SIGIL»(hello #{String})" =
                 hovered |> strip_cursor() |> decorate(result.range) |> String.trim()
      end)
    end
  end

  defp with_indexed(project, code, fun) do
    tmp_dir = Fixtures.file_path(project, "lib/tmp")

    tmp_path =
      tmp_dir
      |> Path.join("tmp_indexed_#{rand_hex(10)}.ex")

    File.mkdir_p!(tmp_dir)

    with_tmp_file(tmp_path, code, fn ->
      uri = Document.Path.ensure_uri(tmp_path)
      {:ok, _document} = Document.Store.open_temporary(uri)

      {:ok, entries} = Search.Indexer.Source.index(tmp_path, code)
      :ok = Store.replace(project, entries)

      try do
        fun.()
      after
        Document.Store.close(uri)
      end
    end)
  end

  # combine compilation (for docs) and indexing (for delegate detection)
  defp with_compiled_and_indexed(project, code, fun) do
    tmp_dir = Fixtures.file_path(project, "lib/tmp")

    tmp_path =
      tmp_dir
      |> Path.join("tmp_#{rand_hex(10)}.ex")

    File.mkdir_p!(tmp_dir)

    with_tmp_file(tmp_path, code, fn ->
      # compile the code so docs are available
      {:ok, compile_path} =
        Engine.Mix.in_project(project, fn _ ->
          Mix.Project.compile_path()
        end)

      {:ok, modules, _} =
        EngineApi.call(project, Kernel.ParallelCompiler, :compile_to_path, [
          [tmp_path],
          compile_path
        ])

      # index the code so delegate metadata is available
      {:ok, entries} = Search.Indexer.Source.index(tmp_path, code)
      :ok = Store.replace(project, entries)

      try do
        fun.()
      after
        for module <- modules do
          EngineApi.call(project, :code, :delete, [module])
          File.rm!(Path.join(compile_path, Atom.to_string(module) <> ".beam"))
        end
      end
    end)
  end

  defp hover(project, hovered) do
    Expert.Project.Store.add_projects([project])

    with {position, hovered} <- pop_cursor(hovered),
         {:ok, document} <- document_with_content(project, hovered),
         {:ok, request} <- hover_request(document.uri, position) do
      context = Context.new(document.uri, document, project)
      Handlers.Hover.handle(request, context)
    end
  end

  defp document_with_content(project, content) do
    uri =
      project
      |> Fixtures.file_path(Path.join("lib", "my_doc.ex"))
      |> Document.Path.ensure_uri()

    case Document.Store.open(uri, content, 1) do
      :ok ->
        Document.Store.fetch(uri)

      {:error, :already_open} ->
        Document.Store.close(uri)
        document_with_content(project, content)

      error ->
        error
    end
  end

  defp hover_request(path, %Position{} = position) do
    hover_request(path, position.line, position.character)
  end

  defp hover_request(path, line, char) do
    uri = Document.Path.ensure_uri(path)

    with {:ok, _} <- Document.Store.open_temporary(uri) do
      req = %Requests.TextDocumentHover{
        id: Expert.Protocol.Id.next(),
        params: %Structures.HoverParams{
          # convert line and char to zero-based
          position: %Structures.Position{line: line - 1, character: char - 1},
          text_document: %Structures.TextDocumentIdentifier{uri: uri}
        }
      }

      Convert.to_native(req)
    end
  end
end
