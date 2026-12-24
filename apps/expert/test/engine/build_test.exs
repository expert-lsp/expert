defmodule Engine.BuildTest do
  use ExUnit.Case
  use Patch

  import Forge.EngineApi.Messages
  import Forge.Test.DiagnosticSupport
  import Forge.Test.Fixtures

  alias Elixir.Features
  alias Engine.Build
  alias Expert.EngineApi
  alias Expert.EngineNode
  alias Expert.EngineSupervisor
  alias Forge.Diagnostic
  alias Forge.Document
  alias Forge.Project

  @project_compile_timeout :timer.seconds(15)

  def compile_document(%Project{} = project, file_path \\ nil, source_code) do
    uri =
      if is_binary(file_path) do
        Document.Path.to_uri(file_path)
      else
        sequence = System.unique_integer([:monotonic, :positive])

        project
        |> Project.root_path()
        |> Path.join(to_string(sequence))
        |> Path.join("file.ex")
        |> Document.Path.to_uri()
      end

    source = Document.new(uri, source_code, 0)
    EngineApi.call(project, Build, :force_compile_document, [source])
  end

  def with_project(project_name) do
    project_name = to_string(project_name)
    fixture_dir = Path.join(fixtures_path(), project_name)
    project = Project.new("file://#{fixture_dir}")

    project
    |> Project.workspace_path()
    |> File.rm_rf()

    {:ok, _} =
      start_supervised({DynamicSupervisor, Expert.EngineBuild.DynamicSupervisor.options()})

    {:ok, _} = start_supervised(Expert.EngineBuilds)
    {:ok, _} = start_supervised(Forge.NodePortMapper)
    {:ok, _} = start_supervised({EngineSupervisor, project})
    {:ok, _, _} = EngineNode.start(project)
    EngineApi.register_listener(project, self(), [:all])

    {:ok, project}
  end

  def with_empty_module(%{project: project}) do
    module = ~S[
      defmodule UnderTest do
        def test?, do: true
      end
    ]
    compile_document(project, module)
    assert_receive file_compiled()
    :ok
  end

  def with_metadata_project(_) do
    {:ok, project} = with_project(:project_metadata)
    {:ok, project: project}
  end

  def with_parse_errors_project(_) do
    {:ok, project} = with_project(:parse_errors)
    {:ok, project: project}
  end

  describe "compiling a project" do
    test "sends a message when complete " do
      {:ok, project} = with_project(:project_metadata)
      patch(Engine.Build.Project, :maybe_load_modules, :ok)
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :success), @project_compile_timeout
    end

    test "receives metadata about the defined modules" do
      {:ok, project} = with_project(:project_metadata)

      EngineApi.schedule_compile(project, true)
      assert_receive project_compiled(status: :success), @project_compile_timeout
      assert_received module_updated(name: ProjectMetadata, functions: functions)

      assert {:zero_arity, 0} in functions
      assert {:one_arity, 1} in functions
      assert {:two_arity, 2} in functions
    end
  end

  describe "compiling an umbrella project" do
    test "unsaved child mix.exs edits leave the loaded child project intact" do
      {:ok, project} = with_project(:umbrella)
      EngineApi.schedule_compile(project, true)
      assert_receive project_compiled(status: :success), @project_compile_timeout
      assert_receive project_diagnostics(diagnostics: [])

      mix_path = Path.join([Project.root_path(project), "apps", "first", "mix.exs"])
      mix_uri = Document.Path.to_uri(mix_path)
      source = File.read!(mix_path)
      original = EngineApi.call(project, Umbrella.First.MixProject, :project)

      bad_source = String.replace(source, "def project do", "def project do\n    foo()")
      compile_document(project, mix_path, bad_source)

      assert_receive file_compiled(status: :success, uri: ^mix_uri)
      assert_receive file_diagnostics(uri: ^mix_uri, diagnostics: [])
      assert EngineApi.call(project, Umbrella.First.MixProject, :project) == original

      changed_source = String.replace(source, "0.1.0", "0.2.0")
      compile_document(project, mix_path, changed_source)

      assert_receive file_compiled(status: :success, uri: ^mix_uri)
      assert_receive file_diagnostics(uri: ^mix_uri, diagnostics: [])
      assert EngineApi.call(project, Umbrella.First.MixProject, :project) == original

      EngineApi.schedule_compile(project, true)
      assert_receive project_compiled(status: :success), @project_compile_timeout
      assert_receive project_diagnostics(diagnostics: [])
    end

    test "it sends a message when compilation is complete" do
      {:ok, project} = with_project(:umbrella)
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :success), :timer.seconds(15)
      assert_receive project_diagnostics(diagnostics: [])

      assert_receive module_updated(name: Umbrella.First, functions: functions)

      assert {:arity_0, 0} in functions
      assert {:arity_1, 1} in functions
      assert {:arity_2, 2} in functions

      assert_receive module_updated(name: Umbrella.Second, functions: functions)

      assert {:arity_0, 0} in functions
      assert {:arity_1, 1} in functions
      assert {:arity_2, 2} in functions
    end

    test "writes each app's imported calls next to its beams" do
      {:ok, project} = with_project(:umbrella)
      EngineApi.schedule_compile(project, true)
      assert_receive project_compiled(status: :success), :timer.seconds(15)

      for {app, module} <- [first: Umbrella.First, second: Umbrella.Second] do
        assert [path] =
                 Forge.Path.glob([
                   Project.versioned_build_path(project),
                   "*/lib/#{app}/ebin/#{module}.imported_calls"
                 ])

        assert {file, calls} = path |> File.read!() |> :erlang.binary_to_term()

        assert Forge.Path.native(file) ==
                 Forge.Path.native(
                   Path.join(Project.root_path(project), "apps/#{app}/lib/umbrella/#{app}.ex")
                 )

        assert {2, 3, "Elixir.Kernel", "def", 2} in calls
      end
    end
  end

  describe "compiling a document" do
    setup [:with_metadata_project]

    test "sends the document and the imported calls traced from it", %{project: project} do
      source = ~S[
        defmodule Traced do
          def run(list), do: length(list)
        end
      ]
      compile_document(project, source)

      assert_receive file_compiled(
                       status: :success,
                       document: %Document{} = document,
                       imported_calls: [{Traced, calls}]
                     )

      assert Document.to_string(document) == source
      assert {3, 30, "Elixir.Kernel", "length", 1} in calls
    end

    test "sends no imported calls for a document that fails to compile", %{project: project} do
      source = ~S[
        defmodule Failing do
          def run(list), do: missing(list)
        end
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :error, document: %Document{}, imported_calls: [])
    end
  end

  describe "compiling a project that has errors" do
    test "it reports the errors" do
      {:ok, project} = with_project(:compilation_errors)
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :error), @project_compile_timeout
      assert_receive project_diagnostics(diagnostics: [%Diagnostic{}])
    end
  end

  describe "compiling transformed block AST" do
    test "does not add token metadata that breaks generated AST formatting" do
      {:ok, project} = with_project(:token_metadata_compilation)
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :success), @project_compile_timeout
      assert_receive project_diagnostics(diagnostics: [])
    end
  end

  describe "compilng a project with parse errors" do
    setup :with_parse_errors_project

    @feature_condition span_in_diagnostic?: false
    @tag execute_if(@feature_condition)
    test "stuff", %{project: project} do
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :error)
      assert_receive project_diagnostics(diagnostics: [%Diagnostic{} = diagnostic])

      assert diagnostic.uri
      assert diagnostic.message =~ "SyntaxError"
    end

    @feature_condition span_in_diagnostic?: true
    @tag execute_if(@feature_condition)
    test "stuff when #{inspect(@feature_condition)}", %{project: project} do
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :error), @project_compile_timeout
      assert_receive project_diagnostics(diagnostics: [%Diagnostic{} = diagnostic])

      assert diagnostic.uri
      assert diagnostic.position == {4, 24}

      assert diagnostic.message =~
               "** (MismatchedDelimiterError) mismatched delimiter found on lib/parse_errors.ex:15"
    end
  end

  describe "when compiling a project that has warnings" do
    test "it reports them" do
      {:ok, project} = with_project(:compilation_warnings)
      patch(Engine.Build.Project, :maybe_load_modules, :ok)
      EngineApi.schedule_compile(project, true)

      assert_receive project_compiled(status: :success), @project_compile_timeout
      assert_receive project_diagnostics(diagnostics: diagnostics)

      assert [%Diagnostic{}, %Diagnostic{}] = diagnostics

      for diagnostic <- diagnostics do
        assert diagnostic.uri
      end
    end
  end

  test "does not report defined protocol functions as undefined" do
    {:ok, project} = with_project(:protocol_diagnostics)
    EngineApi.schedule_compile(project, true)

    assert_receive project_compiled(status: :success), @project_compile_timeout
    assert_receive project_diagnostics(diagnostics: [])
  end

  def with_patched_state_timeout(_) do
    patch(Engine.Build.State, :should_compile?, true)
    patch(Engine.Build.State, :edit_window_millis, 50)
    :ok
  end

  describe "compiling source files" do
    setup [:with_metadata_project, :with_empty_module, :with_patched_state_timeout]

    test "a bad infix edit in mix.exs does not poison later document compiles", %{
      project: project
    } do
      mix_path = Project.mix_exs_path(project)

      bad_mix_exs =
        mix_path
        |> File.read!()
        |> String.replace("deps: deps()", "deps: deps() <~> []")

      mix_uri = Document.Path.to_uri(mix_path)
      compile_document(project, mix_path, bad_mix_exs)

      assert_receive file_compiled(status: :success, uri: ^mix_uri)
      assert_receive file_diagnostics(uri: ^mix_uri, diagnostics: [])

      compile_document(project, "defmodule AfterBadMix do\n  def ok, do: :ok\nend\n")

      assert_receive file_compiled(status: :success, uri: after_bad_mix_uri)
      assert_receive file_diagnostics(uri: ^after_bad_mix_uri, diagnostics: [])

      assert EngineApi.call(project, Code, :ensure_loaded?, [ProjectMetadata.MixProject])

      assert EngineApi.call(project, Kernel, :function_exported?, [
               ProjectMetadata.MixProject,
               :project,
               0
             ])
    end

    test "syntax errors in mix.exs still produce parser diagnostics and do not poison later compiles",
         %{
           project: project
         } do
      mix_path = Project.mix_exs_path(project)

      bad_mix_exs =
        "defmodule ProjectMetadata.MixProject do\n  def project do\n    [\n  end\nend\n"

      compile_document(project, mix_path, bad_mix_exs)

      assert_receive file_compiled(status: :error, uri: mix_uri)
      assert mix_uri == Document.Path.to_uri(mix_path)
      assert_receive file_diagnostics(uri: ^mix_uri, diagnostics: [%Diagnostic{} | _])

      compile_document(project, "defmodule AfterBadSyntaxMix do\n  def ok, do: :ok\nend\n")

      assert_receive file_compiled(status: :success, uri: after_bad_mix_uri)
      assert_receive file_diagnostics(uri: ^after_bad_mix_uri, diagnostics: [])

      assert EngineApi.call(project, Code, :ensure_loaded?, [ProjectMetadata.MixProject])

      assert EngineApi.call(project, Kernel, :function_exported?, [
               ProjectMetadata.MixProject,
               :project,
               0
             ])
    end

    test "handles syntax errors", %{project: project} do
      source = ~S[
        defmodule WithErrors do
          def error do
            %{,}
          end
        end
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :error)
      assert_receive file_diagnostics(diagnostics: [diagnostic])

      assert %Diagnostic{} = diagnostic
      assert diagnostic.uri
      assert diagnostic.severity == :error
      assert diagnostic.message =~ ~S[syntax error before: ',']
      assert diagnostic.position == {4, 15}
    end

    @feature_condition details_in_context?: false
    @tag execute_if(@feature_condition)
    test "handles missing token errors", %{project: project} do
      source = ~S[%{foo: 3]
      compile_document(project, source)

      assert_receive file_compiled(status: :error)
      assert_receive file_diagnostics(diagnostics: [diagnostic])

      assert %Diagnostic{} = diagnostic
      assert diagnostic.uri
      assert diagnostic.severity == :error
      assert diagnostic.message =~ ~S[missing terminator: }]
      assert diagnostic.position == {1, 9}
    end

    test "handles compile errors", %{project: project} do
      source = ~S[
        doesnt_exist()
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :error)
      assert_receive file_diagnostics(diagnostics: [diagnostic])

      assert %Diagnostic{} = diagnostic
      assert diagnostic.uri
      assert diagnostic.severity == :error
      assert diagnostic.message =~ ~S[undefined function doesnt_exist/0]

      if Features.with_diagnostics?() do
        assert diagnostic.position == {2, 9}
      else
        assert diagnostic.position == 2
      end
    end

    test "handles function clause errors", %{project: project} do
      source = ~S[
        f = fn 1 -> :correct end
        f.(3)
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :error)
      assert_receive file_diagnostics(diagnostics: [diagnostic])

      assert %Diagnostic{} = diagnostic
      assert diagnostic.uri
      assert diagnostic.severity == :error
      assert diagnostic.message =~ "no function clause matching"
      assert diagnostic.position == 2
    end

    test "handles compile errors with suggestions", %{project: project} do
      source = ~S[

        IO.ins
      ]
      compile_document(project, "my_test.ex", source)

      assert_receive file_compiled(status: :error)
      assert_receive file_diagnostics(diagnostics: [diagnostic])
      assert diagnostic.severity == :error
      assert diagnostic.uri =~ "my_test.ex"
      assert diagnostic.message =~ "function IO.ins/0 is undefined or private"
      assert diagnostic.position == {3, 12}
    end

    @feature_condition span_in_diagnostic?: false
    @tag execute_if(@feature_condition)
    test "reports unused variables", %{project: project} do
      source = ~S[
        defmodule WithWarnings do
          def error do
            unused = 3
          end
        end
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :success)
      assert_receive file_diagnostics(diagnostics: [%Diagnostic{} = diagnostic])

      assert diagnostic.uri
      assert diagnostic.severity == :warning
      assert diagnostic.message =~ ~S[variable "unused" is unused]

      if Features.with_diagnostics?() do
        assert diagnostic.position == {4, 13}
      else
        assert diagnostic.details == {WithWarnings, :error, 0}
        assert diagnostic.position == 4
      end
    end

    @feature_condition span_in_diagnostic?: false
    @tag execute_if(@feature_condition)
    test "reports missing parens", %{project: project} do
      source = ~S[
        defmodule WithWarnings do
          def error do
            calc
          end

          defp calc do
            3
          end
        end
      ]
      compile_document(project, source)

      assert_receive file_diagnostics(diagnostics: [%Diagnostic{} = diagnostic | _])
      assert diagnostic.uri

      if Features.with_diagnostics?() do
        assert diagnostic.severity == :error

        assert diagnostic.message =~
                 ~s[undefined variable "calc"]

        assert diagnostic.position == {4, 13}
      else
        assert_receive file_compiled(status: :success)
        assert diagnostic.severity == :warning
        assert diagnostic.details == {WithWarnings, :error, 0}
        assert diagnostic.position == 4

        assert diagnostic.message =~
                 ~S[warning: variable "calc" does not exist and is being expanded to "calc()"]
      end
    end

    @feature_condition span_in_diagnostic?: false
    @tag execute_if(@feature_condition)
    test "reports unused defp functions", %{project: project} do
      source = ~S[
        defmodule UnusedDefp do
          defp unused do
          end
        end
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :success)
      assert_receive file_diagnostics(diagnostics: [%Diagnostic{} = diagnostic])

      assert diagnostic.uri
      assert diagnostic.severity == :warning
      assert diagnostic.position == 3
      assert diagnostic.message =~ ~S[function unused/0 is unused]
      assert diagnostic.details == nil
    end

    @feature_condition span_in_diagnostic?: false
    @tag execute_if(@feature_condition)
    test "handles undefined usages", %{project: project} do
      source = ~S[
        defmodule WithUndefinedFunction do
          def error do
            unknown_fn()
          end
        end
      ]
      compile_document(project, source)

      assert_receive file_compiled(status: :error)
      assert_receive file_diagnostics(diagnostics: [diagnostic])

      assert diagnostic.uri
      assert diagnostic.severity == :error
      assert diagnostic.position == 4
      assert diagnostic.message =~ ~S[undefined function unknown_fn/0]
      assert diagnostic.details == nil
    end

    @feature_condition span_in_diagnostic?: false
    @tag execute_if(@feature_condition)
    test "reports multiple errors", %{project: project} do
      source = ~S[
        defmodule WithFiveErrors do
          def error(unused_1, unused_2) do
            unknown_fn()
            unused_3 = other_unknown()
          end
        end
      ]

      compile_document(project, source)

      assert_receive file_compiled(status: :error)

      assert_receive file_diagnostics(diagnostics: [_, _, _] = diagnostics)
      assert length(diagnostics) == 3
    end

    test "adding a new module notifies the listener", %{project: project} do
      source = ~S[
      defmodule NewModule do
      end
      ]

      compile_document(project, source)
      assert_receive module_updated(name: NewModule, functions: [])
    end

    test "adding a non-loaded module notifies the listener", %{project: project} do
      source = ~S[
      defmodule NotLoaded do
        @compile {:autoload, false}
        defstruct loaded: false
      end
      ]
      compile_document(project, source)

      assert_receive module_updated(name: NotLoaded, struct: fields)
      assert [%{field: :loaded, required?: true}] = fields
    end

    test "adding multiple modules notifies the listener for each module", %{project: project} do
      source = ~S[
        defmodule FirstModule do
        end

        defmodule SecondModule do
        end

        defmodule ThirdModule do
        end
      ]
      compile_document(project, source)

      assert_receive module_updated(name: FirstModule)
      assert_receive module_updated(name: SecondModule)
      assert_receive module_updated(name: ThirdModule)
    end

    test "adding a function notifies the listener", %{project: project} do
      source = ~S[
        defmodule UnderTest do
          def added_function(a, b) do
            a + b
          end
        end
      ]

      compile_document(project, source)
      assert_receive module_updated(name: UnderTest, functions: [added_function: 2])
    end

    test "removing a function notifies the listener", %{project: project} do
      initial = ~S[
      defmodule Remove do
        def remove_me do
        end
      end
      ]

      removed = ~S[
        defmodule Remove do
        end
      ]

      compile_document(project, initial)
      assert_receive module_updated()

      compile_document(project, removed)
      assert_receive module_updated(name: Remove, functions: [])
    end

    test "changing a function's arity notifies the listener", %{project: project} do
      initial = ~S[
        defmodule ArityChange do
          def arity(_) do
          end
        end
      ]
      compile_document(project, initial)
      assert_receive module_updated(name: ArityChange, functions: [arity: 1])

      changed = ~S[
        defmodule ArityChange do
          def arity(_, _) do
          end
        end
      ]
      compile_document(project, changed)
      assert_receive module_updated(name: ArityChange, functions: [arity: 2])
    end

    test "adding a macro notifies the listener", %{project: project} do
      changed = ~S[
       defmodule UnderTest do
        defmacro something(a) do
          quote do
            a + 1
          end
        end
       end
      ]
      compile_document(project, changed)
      assert_receive module_updated(name: UnderTest, macros: [something: 1])
    end

    test "removing a macro notifies the listener", %{project: project} do
      initial = ~S[
      defmodule RemoveMacro do
        defmacro remove_me do
        end
      end
      ]

      removed = ~S[
        defmodule RemoveMacro do
        end
      ]

      compile_document(project, initial)
      assert_receive module_updated()

      compile_document(project, removed)
      assert_receive module_updated(name: RemoveMacro, macros: [])
    end

    test "changing a macro's arity notifies the listener", %{project: project} do
      initial = ~S[
        defmodule ArityChange do
          defmacro arity(_) do
          end
        end
      ]
      compile_document(project, initial)
      assert_receive module_updated(name: ArityChange, macros: [arity: 1])

      changed = ~S[
        defmodule ArityChange do
          defmacro arity(_, _) do
          end
        end
      ]
      compile_document(project, changed)
      assert_receive module_updated(name: ArityChange, macros: [arity: 2])
    end
  end

  describe "app config" do
    setup [:with_metadata_project]

    test "allows config to be read", %{project: project} do
      initial = ~S[
        defmodule WithConfig do
          @date_module Application.compile_env(:project_metadata, :date_module)
          @date_module.utc_today()
        end
      ]

      compile_document(project, initial)
      assert_receive file_compile_requested(uri: file_uri)
      assert_receive file_diagnostics(uri: ^file_uri, diagnostics: [])
    end
  end

  def loaded?(project, module) do
    EngineApi.call(project, Code, :ensure_loaded?, [module])
  end

  describe "module sanitization" do
    setup [:with_metadata_project]

    test "editing a module clears intermediate modules", %{project: project} do
      source = ~S[
        defmodule Module.<edit>.Submodule do
          def my_fun do
          end
        end
      ]

      for submodule <- ~w(S Su Sub),
          source = String.replace(source, "<edit>", submodule),
          module_name = Module.concat(["Module", submodule, "Submodule"]) do
        compile_document(project, __ENV__.file, source)

        assert_receive module_updated(name: ^module_name)
      end

      refute loaded?(project, Module.S.Submodule)
      refute loaded?(project, Module.Su.Submodule)
      assert loaded?(project, Module.Sub.Submodule)
    end

    test "empty modules are kept", %{project: project} do
      source = ~S[
        defmodule EmptyModule do
        end
      ]
      compile_document(project, source)
      assert_receive file_compiled(status: :success)
      assert loaded?(project, EmptyModule)
    end

    test "a module that defines a function is kept", %{project: project} do
      source = ~S[
        defmodule WithAFunction do
          def has_function?, do: true
        end
      ]
      compile_document(project, source)
      assert_receive file_compiled(status: :success)
      assert loaded?(project, WithAFunction)
    end

    test "a module that defines a macro is kept", %{project: project} do
      source = ~S[
        defmodule WithAMacro do
          defmacro has_macro?, do: true
        end
      ]
      compile_document(project, source)
      assert_receive file_compiled(status: :success)
      assert loaded?(project, WithAMacro)
    end

    test "a module that defines a struct is kept", %{project: project} do
      source = ~S[
        defmodule WithAStruct do
          defstruct name: nil, value: nil
        end
      ]
      compile_document(project, source)
      assert_receive file_compiled(status: :success)
      assert loaded?(project, WithAStruct)
    end

    test "a module with typespecs is kept", %{project: project} do
      source = ~S[
        defmodule WithAType do
          @type mod_type :: integer
        end
      ]
      compile_document(project, source)
      assert_receive file_compiled(status: :success)
      assert loaded?(project, WithAType)
    end
  end

  describe ".exs files" do
    setup do
      start_supervised!({Forge.NodePortMapper, []})
      start_supervised!(Engine.Dispatch)
      start_supervised!(Engine.ModuleMappings)
      start_supervised!(Build.CaptureServer)
      :ok
    end

    test "should not run top-level forms" do
      source = ~S[
        IO.puts("fail")
      ]

      doc = Document.new("file:///file.exs", source, 0)

      captured =
        ExUnit.CaptureIO.capture_io(fn ->
          Build.Document.compile(doc)
        end)

      refute captured =~ "fail"
    end
  end

  if Features.after_verify?() do
    describe "exceptions during compilation" do
      test "compiling a project with callback errors" do
        {:ok, project} = with_project(:compilation_callback_errors)
        patch(Engine.Build.Project, :maybe_load_modules, :ok)
        EngineApi.schedule_compile(project, false)
        assert_receive project_compiled(status: :error), @project_compile_timeout
        assert_receive project_diagnostics(diagnostics: [diagnostic])

        file_name =
          diagnostic.uri
          |> Document.Path.ensure_path()
          |> Path.basename()

        assert file_name == "compile_callback_error.ex"
        assert diagnostic.position == 4
        assert diagnostic.severity == :error
        assert diagnostic.message == "boom"
      end

      test "compiling a file with callback errors" do
        document = ~S[
      defmodule WithCallbackErrors do
        @after_verify __MODULE__
        def __after_verify__(_) do
          raise "boom"
        end
      end
      ]
        {:ok, project} = with_project(:project)
        compile_document(project, document)
        assert_receive file_compiled(status: :error)
        assert_receive file_diagnostics(diagnostics: [diagnostic])
        assert diagnostic.message == "boom"
        assert diagnostic.position == 1
      end
    end
  end
end
