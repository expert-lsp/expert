defmodule Engine.Compilation.TracerTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.EngineApi.Messages

  alias Engine.Compilation.Tracer

  defmodule Fixture do
    defstruct [:field]

    def visible(argument), do: argument
    defmacro generated, do: :ok
  end

  setup do
    test_pid = self()

    patch(Engine, :broadcast, fn message ->
      send(test_pid, message)
      :ok
    end)

    :ok
  end

  test "broadcasts metadata for a compiled module" do
    env = %{__ENV__ | file: "fixture.ex", module: Fixture, lexical_tracker: self()}

    Tracer.document_compile(fn ->
      assert :ok = Tracer.trace({:on_module, <<>>, "fixture.ex"}, env)
    end)

    assert_receive module_updated(
                     file: "fixture.ex",
                     functions: functions,
                     macros: macros,
                     name: Fixture,
                     struct: struct
                   )

    assert {:visible, 1} in functions
    assert {:generated, 0} in macros
    assert %{field: :field, required?: false} in struct
  end

  test "returns a document compile's imported calls with their positions" do
    env = %{__ENV__ | file: "fixture.ex", module: Fixture, lexical_tracker: self()}

    assert {:ok, [{Fixture, imported_calls}]} =
             Tracer.document_compile(fn ->
               assert :ok =
                        Tracer.trace(
                          {:imported_function, [line: 3, column: 5], Enum, :map, 2},
                          env
                        )

               assert :ok =
                        Tracer.trace({:imported_macro, [line: 4, column: 7], Kernel, :if, 2}, env)

               assert :ok = Tracer.trace({:imported_function, [line: 5], Enum, :sum, 1}, env)

               assert :ok =
                        Tracer.trace(
                          {:imported_function, [line: 1, column: 1], Enum, :join, 1},
                          %{env | file: "fixture.eex", function: {:hello, 1}}
                        )

               assert :ok = Tracer.trace({:on_module, <<>>, "fixture.ex"}, env)
               assert :ok = Tracer.trace(:stop, %{env | module: nil})
               :ok
             end)

    assert Enum.sort(imported_calls) == [
             {3, 5, "Elixir.Enum", "map", 2},
             {4, 7, "Elixir.Kernel", "if", 2}
           ]
  end

  test "drops the imported calls of a module the file never defined" do
    env = %{__ENV__ | file: "fixture.ex", module: Fixture, lexical_tracker: self()}

    assert {:error, []} =
             Tracer.document_compile(fn ->
               assert :ok =
                        Tracer.trace(
                          {:imported_function, [line: 3, column: 5], Enum, :map, 2},
                          env
                        )

               assert :ok = Tracer.trace(:stop, %{env | module: nil})
               :error
             end)

    assert {:ok, [{Fixture, []}]} =
             Tracer.document_compile(fn ->
               assert :ok = Tracer.trace({:on_module, <<>>, "fixture.ex"}, env)
               assert :ok = Tracer.trace(:stop, %{env | module: nil})
               :ok
             end)
  end

  @tag :tmp_dir
  test "writes a project build's imported calls next to its beams by file", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule TracerTest.MixProject do
      use Mix.Project
      def project, do: [app: :tracer_test, version: "0.1.0"]
    end
    """)

    compiler_options = Code.compiler_options()
    on_exit(fn -> Code.compiler_options(compiler_options) end)
    Code.compiler_options(tracers: [Tracer], parser_options: [columns: true])

    compile_path =
      Mix.Project.in_project(
        :tracer_test,
        tmp_dir,
        [build_path: Path.join(tmp_dir, "_build")],
        fn _ ->
          File.mkdir_p!(Mix.Project.compile_path())
          Code.compile_string(user_source(TracerTest.Build), "traced.ex")
          Mix.Project.compile_path()
        end
      )

    traced = Forge.Path.normalize(Path.join(tmp_dir, "traced.ex"))

    assert %{^traced => %{calls: calls, environments: []}} =
             info(compile_path, "Elixir.TracerTest.Build.User")

    assert {14, 5, "Elixir.TracerTest.Build.Helpers", "helper", 1} in calls
    assert {15, 5, "Elixir.TracerTest.Build.Helpers", "helper_macro", 1} in calls
  end

  @tag :tmp_dir
  test "writes the calls and environments of each file the module compiled code from",
       %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule TracerTest.EnvironmentProject do
      use Mix.Project
      def project, do: [app: :tracer_environment, version: "0.1.0"]
    end
    """)

    template = Path.join(tmp_dir, "hello.eex")

    File.write!(
      template,
      "Hello <%= upcase(name) %><%= kept(name) %>" <>
        "<% import Elixir.String, only: [downcase: 1] %><%= downcase(name) %>"
    )

    helpers = """
    defmodule TracerTest.Environment.Helpers do
      def helper(value), do: value
      def other(value), do: value

      defmacro setup do
        quote do
          import TracerTest.Environment.Helpers, only: [helper: 1, kept: 1]
          import String, only: [upcase: 1]
          alias TracerTest.Environment.Helpers, as: Setup
          alias TracerTest.Environment.Helpers, as: String
        end
      end

      defmacro kept(value) do
        quote location: :keep do
          helper(unquote(value))
        end
      end
    end
    """

    source = """
    defmodule TracerTest.Environment.Mailer do
      use GenServer

      require EEx
      require TracerTest.Environment.Helpers

      TracerTest.Environment.Helpers.setup()

      EEx.function_from_file(:def, :hello, #{inspect(template)}, [:name])
      alias Enum, as: Setup, warn: false
      EEx.function_from_file(:def, :again, #{inspect(template)}, [:name])

      def init(value), do: {:ok, helper(value)}
    end
    """

    compiler_options = Code.compiler_options()
    on_exit(fn -> Code.compiler_options(compiler_options) end)
    Code.compiler_options(tracers: [Tracer], parser_options: [columns: true])

    compile_path =
      Mix.Project.in_project(
        :tracer_environment,
        tmp_dir,
        [build_path: Path.join(tmp_dir, "_build")],
        fn _ ->
          File.mkdir_p!(Mix.Project.compile_path())
          Code.compile_string(helpers, "helpers.ex")
          Code.compile_string(source, "traced.ex")
          Mix.Project.compile_path()
        end
      )

    traced = Forge.Path.normalize(Path.join(tmp_dir, "traced.ex"))

    assert %{^template => templated, ^traced => %{calls: calls, environments: []}} =
             info = info(compile_path, "Elixir.TracerTest.Environment.Mailer")

    assert map_size(info) == 2
    assert {13, 30, "Elixir.TracerTest.Environment.Helpers", "helper", 1} in calls
    refute Enum.any?(calls, &(elem(&1, 3) in ["upcase", "downcase"]))

    assert Enum.uniq(templated.calls) == [
             {1, 11, "Elixir.String", "upcase", 1},
             {1, 30, "Elixir.TracerTest.Environment.Helpers", "kept", 1},
             {1, 94, "Elixir.String", "downcase", 1}
           ]

    # the scope at the first event of a function in the file, before imports in it
    assert [again, environment] = Enum.sort_by(templated.environments, & &1.function)
    refute {"Elixir.String", "downcase", 1} in environment.imports
    assert again.function == {"again", 1}
    assert again.aliases[["Setup"]] == "Elixir.Enum"
    assert environment.function == {"hello", 1}

    assert environment.aliases == %{
             ["Setup"] => "Elixir.TracerTest.Environment.Helpers",
             ["String"] => "Elixir.TracerTest.Environment.Helpers"
           }

    assert {"Elixir.TracerTest.Environment.Helpers", "helper", 1} in environment.imports
    refute {"Elixir.TracerTest.Environment.Helpers", "other", 1} in environment.imports
    assert {"Elixir.Kernel", "is_nil", 1} in environment.imports

    helpers_file = Forge.Path.normalize(Path.join(tmp_dir, "helpers.ex"))

    assert %{^helpers_file => %{environments: []}} =
             helpers = info(compile_path, "Elixir.TracerTest.Environment.Helpers")

    assert map_size(helpers) == 1
  end

  defp info(compile_path, module) do
    compile_path |> Path.join("#{module}.expert_info") |> File.read!() |> :erlang.binary_to_term()
  end

  @tag :tmp_dir
  test "compiles in an umbrella project without writing files", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule TracerTest.UmbrellaProject do
      use Mix.Project
      def project, do: [apps_path: "apps"]
    end
    """)

    compiler_options = Code.compiler_options()
    on_exit(fn -> Code.compiler_options(compiler_options) end)
    Code.compiler_options(tracers: [Tracer], parser_options: [columns: true])

    Mix.Project.in_project(:tracer_umbrella, tmp_dir, fn _ ->
      Code.compile_string(user_source(TracerTest.Umbrella), "traced.ex")
    end)

    assert File.ls!(tmp_dir) == ["mix.exs"]
  end

  test "returns a document compile's imported calls without writing files" do
    compiler_options = Code.compiler_options()
    on_exit(fn -> Code.compiler_options(compiler_options) end)
    Code.compiler_options(tracers: [Tracer], parser_options: [columns: true])

    {_compiled, modules} =
      Tracer.document_compile(fn ->
        Code.compile_string(user_source(TracerTest.Document), "traced.ex")
      end)

    assert {TracerTest.Document.User, calls} = List.keyfind(modules, TracerTest.Document.User, 0)
    assert {14, 5, "Elixir.TracerTest.Document.Helpers", "helper", 1} in calls
    assert {15, 5, "Elixir.TracerTest.Document.Helpers", "helper_macro", 1} in calls
  end

  @tag :tmp_dir
  test "removes the info of modules that no longer have a beam and older imported calls files",
       %{tmp_dir: tmp_dir} do
    ebin = Path.join(tmp_dir, "lib/app/ebin")
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "Elixir.Kept.beam"), "")
    File.write!(Path.join(ebin, "Elixir.Kept.expert_info"), "")
    File.write!(Path.join(ebin, "Elixir.Kept.imported_calls"), "")
    File.write!(Path.join(ebin, "Elixir.Gone.expert_info"), "")

    assert :ok = Tracer.prune_info(tmp_dir)

    assert Enum.sort(File.ls!(ebin)) == ["Elixir.Kept.beam", "Elixir.Kept.expert_info"]
  end

  @tag :tmp_dir
  test "tags a build whose modules have info files after a compile without errors",
       %{tmp_dir: tmp_dir} do
    refute Tracer.tagged?(tmp_dir)

    Tracer.tag(tmp_dir, {:error, []})
    refute Tracer.tagged?(tmp_dir)

    Tracer.tag(tmp_dir, {:ok, []})
    assert Tracer.tagged?(tmp_dir)
  end

  @tag :tmp_dir
  test "forces one compile per engine for a build without the tag", %{tmp_dir: tmp_dir} do
    assert Tracer.force_info?(tmp_dir)
    refute Tracer.force_info?(tmp_dir)

    tagged = Path.join(tmp_dir, "tagged")
    File.mkdir_p!(tagged)
    Tracer.tag(tagged, {:ok, []})
    refute Tracer.force_info?(tagged)
  end

  defp user_source(namespace) do
    namespace = inspect(namespace)

    """
    defmodule #{namespace}.Helpers do
      def helper(value), do: value
      defmacro helper_macro(value), do: value
    end

    defmodule #{namespace}.Using do
      defmacro __using__(_), do: quote(do: import(#{namespace}.Helpers))
    end

    defmodule #{namespace}.User do
      use #{namespace}.Using

      def run(value) do
        helper(value)
        helper_macro(value)
      end
    end
    """
  end
end
