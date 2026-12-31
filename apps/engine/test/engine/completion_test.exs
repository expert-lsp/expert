defmodule Engine.CompletionTest do
  use ExUnit.Case, async: true
  use Patch

  import Forge.Test.CodeSigil
  import Forge.Test.CursorSupport
  import Forge.Test.Fixtures
  import Forge.Test.Quiet

  alias Engine.CodeMod.Format.Cache
  alias Engine.Completion
  alias Engine.Completion.Documentation
  alias Forge.Ast
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias Forge.Document
  alias Forge.Project

  describe "complete/1 in the fields of a struct" do
    test "returns the field completion for current module" do
      source = ~q<
        defmodule Project.Issue do
          defstruct [:message]
          @type t :: %__MODULE__{|}
        end
      >

      [message] = struct_fields(source)
      assert message.name == "message"
    end

    test "returns the field completions for aliased module" do
      source = ~q<
        defmodule Project.Issue do
          alias Project.Issue
          defstruct [:message]
          @type t :: %Issue{|}
        end
      >

      [message] = struct_fields(source)
      assert message.name == "message"
    end

    test "returns the field completions in a struct update" do
      for source <- ["%URI{uri | ho^}", "%URI{uri | port: 1, ho^}", "%URI{uri | ho^st: 1}"] do
        {fields, []} = complete(source, cursor: "^")
        assert "host" in Enum.map(fields, & &1.name)
      end
    end

    test "returns [] when cursor is not in a struct" do
      source = ~q<
        defmodule Project.Issue do
          alias Project.Issue
          defstruct [:message]
          @type t :: %Issue{}|
        end
      >

      assert struct_fields(source) == []
    end

    test "returns the field completions when cursor is in the current module child's arguments" do
      source = ~q<
        defmodule Project do
          defmodule Issue do
            @type t :: %Issue{}
            defstruct [:message]
          end

          def message(%__MODULE__.Issue{|} = issue) do
            issue.message
          end
        end
      >

      [message] = struct_fields(source)
      assert message.name == "message"
    end

    test "returns the field completion when cursor is in an alias child's arguments" do
      source = ~q<
        defmodule Project do
          defmodule Issue do
            defstruct [:message]
          end
        end

        defmodule MyModule do
          alias Project

          def message(%Project.Issue{|} = issue) do
            issue.message
          end
        end
      >

      [message] = struct_fields(source)
      assert message.name == "message"
    end
  end

  describe "callables/3" do
    setup do
      patch(Cache, :fetch_formatter, fn _project, _path ->
        {:ok, nil, [locals_without_parens: [field: 2]]}
      end)

      project = project()
      path = Path.join([Project.root_path(project), "lib", "macros.ex"])

      {:ok, project: project, path: path}
    end

    test "names the arguments of a signature", %{project: project, path: path} do
      callable = {"value", 2, ~S"value(name, opts \\ [])"}

      assert Documentation.callables(project, path, [callable]) == [{["name", "opts"], true}]
    end

    test "names no arguments without a signature", %{project: project, path: path} do
      callable = {"value", 2, nil}

      assert Documentation.callables(project, path, [callable]) == [{nil, true}]
    end

    test "names the arguments of a lower arity without the trailing defaults", %{
      project: project,
      path: path
    } do
      callable = {"value", 2, ~S"value(name, opts \\ [], timeout \\ 5000)"}

      assert Documentation.callables(project, path, [callable]) == [{["name", "opts"], true}]
    end

    test "names the arguments of a callback by its spec", %{project: project, path: path} do
      spec = "handle_info(msg :: :timeout | term(), state :: term()) :: {:noreply, term()}"

      assert Documentation.callables(project, path, [{"handle_info", 2, spec}]) ==
               [{["msg", "state"], true}]
    end

    test "names the argument of `unquote_splicing`", %{project: project, path: path} do
      assert [{["expr"], _}] =
               Documentation.callables(project, path, [
                 {"unquote_splicing", 1, "unquote_splicing(expr)"}
               ])
    end

    test "names an unnamed argument of a callback by its type", %{project: project, path: path} do
      spec = "handle_call(request :: term(), from(), [atom()]) :: {:reply, term(), term()}"

      assert Documentation.callables(project, path, [{"handle_call", 3, spec}]) ==
               [{["request", "from", "arg3"], true}]
    end

    test "names the arguments of a type by its definition", %{project: project, path: path} do
      callables = [{"t", 0, "@type t() :: binary()"}, {"t", 1, "@type t(value) :: [value]"}]

      assert Documentation.callables(project, path, callables) == [{[], true}, {["value"], true}]
    end

    test "names the arguments of an Erlang signature as variables", %{
      project: project,
      path: path
    } do
      callables = [{"next", 2, "next(Table, Key1)"}, {"update_counter", 3, "update_counter/3"}]

      assert Documentation.callables(project, path, callables) ==
               [{["table", "key1"], true}, {nil, true}]
    end

    test "takes no parentheses for a local that the formatter writes without them", %{
      project: project,
      path: path
    } do
      callable = {"field", 2, "field(name, type)"}

      assert Documentation.callables(project, path, [callable]) == [{["name", "type"], false}]
    end
  end

  describe "complete/1" do
    setup do
      patch(Cache, :fetch_formatter, :error)
      :ok
    end

    test "returns the functions and macros of the hint for each arity" do
      {candidates, lookups} = complete("Keyword.pop|")

      assert [%{arity: 2} = pop, %{arity: 3}] =
               candidates |> Enum.filter(&(&1.name == "pop")) |> Enum.sort_by(& &1.arity)

      assert %Candidate.Function{origin: "Keyword", argument_names: ["keywords", "key"]} = pop
      assert pop.summary =~ "Returns"
      assert lookups == [{:functions, "Keyword", "pop", [:public, :delegate]}]

      assert {[%Candidate.Macro{arity: 1}, %Candidate.Macro{arity: 2}], _lookups} =
               complete("&Kernel.defp/|")
    end

    test "returns the names with the typed letters in order" do
      names = fn source ->
        {candidates, _lookups} = complete(source)
        candidates |> Enum.map(& &1.name) |> Enum.uniq()
      end

      assert "get_and_update" in names.("Map.gau|")
      assert "map_every" in names.("Enum.map|")
      assert names.("&Enum.map/|") == ["map"]
      assert names.("Map.pdate|") == []
    end

    test "returns the modules of the alias in front of the braces" do
      for source <- ["alias Task.{Super|", "alias Task.{Supervised, Super|", "alias Task.{|"] do
        {candidates, lookups} = complete(source)

        assert %{full_name: "Task.Supervisor"} =
                 Enum.find(candidates, &(&1.name == "Supervisor"))

        assert [{:modules, "Task.", _hint}] = lookups
      end
    end

    test "returns the modules after a capture operator" do
      {candidates, _lookups} = complete("Enum.map([], &|")
      assert Enum.any?(candidates, &match?(%Candidate.Module{full_name: "String"}, &1))
    end

    test "returns the types of a module that is not compiled" do
      source = "defmodule Cart do\n  @type item :: atom\n  @typep list_of(a) :: [a]\n"

      names = fn {candidates, _lookups} ->
        for %{origin: "Cart"} = type <- candidates, do: type
      end

      assert [%Candidate.Typespec{name: "item", argument_names: []}] =
               names.(complete(source <> "  @spec total(ite|"))

      assert [%Candidate.Typespec{name: "list_of", argument_names: ["a"]}] =
               names.(complete(source <> "  @spec total([list_o|"))

      assert names.(
               complete(source <> "  defmodule Row do\n    @opaque row :: 1\n    @spec a(ite|")
             ) == []
    end

    test "returns which functions implement a callback" do
      implementing = fn source ->
        {[candidate | _], _lookups} = complete(source)
        Map.has_key?(candidate.metadata, :implementing)
      end

      assert implementing.("Engine.Build.handle_cal|")
      refute implementing.("Engine.Build.start_lin|")
    end

    @tag :tmp_dir
    test "returns each arity of a function with default arguments as a callback implementation",
         %{
           tmp_dir: tmp_dir
         } do
      # the default arguments are read from the docs of a beam on the code path
      options = Code.compiler_options()
      Code.compiler_options(docs: true)
      on_exit(fn -> Code.compiler_options(options) end)

      modules =
        Code.compile_string(~S"""
        defmodule Project.Store do
          @callback get(term, term, keyword) :: term
        end

        defmodule Project.Store.Memory do
          @behaviour Project.Store
          def get(name, id, opts \\ []), do: {name, id, opts}
        end
        """)

      for {module, beam} <- modules, do: File.write!(Path.join(tmp_dir, "#{module}.beam"), beam)
      true = Code.append_path(tmp_dir)
      on_exit(fn -> Code.delete_path(tmp_dir) end)

      assert {[%{arity: 2, metadata: metadata}, %{arity: 3, metadata: metadata}], _lookups} =
               complete("Project.Store.Memory.get|")

      assert metadata == %{implementing: true}
    end

    test "returns the functions of the compiler only for a remote call" do
      assert {[_ | _], _lookups} = complete("Enum.module_inf|")
      assert {[], _lookups} = complete("defmodule Cart do\n  def run, do: module_inf|")
    end

    test "returns the functions of an Erlang module" do
      assert {[%Candidate.Function{origin: ":lists", name: "keyfind", arity: 3}], _lookups} =
               complete(":lists.keyfind|")
    end

    test "returns the tags of ExUnit only in a test module" do
      attributes = fn source ->
        {candidates, _lookups} = complete(source)
        for %Candidate.ModuleAttribute{name: name} <- candidates, do: name
      end

      assert "@tag" in attributes.("defmodule CartTest do\n  use ExUnit.Case\n  @ta|")
      assert attributes.("defmodule Cart do\n  @ta|") == []
    end

    test "completes in a module removed by a failed compilation" do
      module = Engine.CompletionTest.Removed
      Code.compile_string("defmodule #{inspect(module)}, do: def(total, do: 1)")
      source = "defmodule #{inspect(module)} do\n  def run, do: ma|"
      assert {[_ | _], _lookups} = complete(source)

      :code.purge(module)
      :code.delete(module)

      assert {[_ | _], _lookups} = complete(source)
    end

    test "returns the functions of a preloaded module" do
      assert {[%Candidate.Function{name: "list_to_binary"}], _lookups} =
               complete(":erlang.list_to_binary|")
    end

    test "returns only what to look up for a module that is not compiled" do
      assert complete("Engine.CompletionTest.Missing.get|") ==
               {[], [{:functions, "Engine.CompletionTest.Missing", "get", [:public, :delegate]}]}
    end

    test "returns the functions and the modules of `__MODULE__`" do
      {candidates, lookups} = complete("defmodule Task do\n  def run, do: __MODULE__.|")

      assert Enum.any?(candidates, &match?(%Candidate.Function{name: "async"}, &1))
      assert Enum.any?(candidates, &match?(%Candidate.Module{name: "Supervisor"}, &1))
      assert {:functions, "Task", "", [:public, :delegate]} in lookups
    end

    test "returns the sigils" do
      {candidates, _lookups} = complete("~|")
      assert %Candidate.Macro{arity: 2} = Enum.find(candidates, &(&1.name == "~D"))
      assert Enum.all?(candidates, &match?("~" <> _, &1.name))
    end

    test "returns no argument names when the documentation has another number of arguments" do
      {candidates, _lookups} = complete("value |> |")
      assert %{argument_names: nil} = Enum.find(candidates, &(&1.name == "%{}"))

      assert %{argument_names: ["fun"]} =
               Enum.find(candidates, &(&1.name == "spawn" and &1.arity == 1))
    end

    test "returns nothing for `__MODULE__` outside of a module" do
      assert complete("__MODULE__.|") == {[], []}
      assert complete("alias __MODULE__.Mod|") == {[], []}
    end

    test "returns the functions of the document that are not compiled" do
      source = ~q<
        defmodule Cart do
          def run(cart) do
            assert total(cart)
            ^
          end

          def total(items, %{} = options \\ %{}), do: {items, options}
          defp total_of(_), do: 1

          defmodule Row do
            def total_row(cart), do: cart
          end
        end
      >

      callables = fn code ->
        {candidates, _lookups} = source |> String.replace("^", code) |> complete()

        for %{arity: _} = found <- candidates,
            do: {found.name, found.argument_names, found.visibility}
      end

      assert Enum.sort(callables.("total|")) == [
               {"total", ["items"], :public},
               {"total", ["items", "options"], :public},
               {"total_of", ["_"], :private}
             ]

      assert length(callables.("__MODULE__.total|")) == 2
      assert callables.("Cart.Row.total|") == [{"total_row", ["cart"], :public}]
    end

    test "returns the functions defined by a macro before it is compiled" do
      source = ~q<
        defmodule Cart do
          use GenServer
          CODE
        end
      >

      callables = fn code ->
        {candidates, _lookups} = source |> String.replace("CODE", code) |> complete()
        for %{arity: _} = found <- candidates, do: {found.name, found.argument_names}
      end

      assert callables.("def run, do: __MODULE__.child_s|") == [{"child_spec", nil}]
    end

    test "returns the functions of a document with a syntax error" do
      source = ~q<
        defmodule Cart do
          def total(items), do: items

          def run do
            foo(1,
            total|
          end
        end
      >

      {candidates, _lookups} = complete(source)
      assert Enum.any?(candidates, &match?(%{name: "total", argument_names: ["items"]}, &1))
    end

    test "returns the overridable functions from `use`" do
      {candidates, _lookups} = complete("defmodule Cart do\n  use GenServer\n  def child_s|\nend")

      assert [%Candidate.Callback{name: "child_spec", arity: 1, origin: nil}] = candidates
    end

    test "returns the modules inside a module in a spec" do
      {candidates, _lookups} = complete("defmodule Cart do\n  @spec run(String.|")

      assert Enum.any?(candidates, &match?(%{full_name: "String.Chars"}, &1))
      assert Enum.any?(candidates, &match?(%Candidate.Typespec{name: "t"}, &1))
    end

    test "returns the modules of the document that are not compiled" do
      {candidates, _lookups} =
        complete(
          "defmodule Cart do\n  defmodule Row do\n    defstruct [:id]\n  end\n\n  def run, do: Cart.R|\nend"
        )

      assert [%Candidate.Struct{full_name: "Cart.Row"}] = candidates
    end

    test "returns the kind of each module" do
      for {name, kind} <- [
            {"Enumerable", Candidate.Protocol},
            {"MapSet", Candidate.Struct},
            {"GenServer", Candidate.Behaviour},
            {"Enum", Candidate.Module}
          ] do
        {candidates, lookups} = complete(name <> "|")
        candidate = Enum.find(candidates, &(&1.full_name == name))

        assert candidate.__struct__ == kind
        assert lookups == [{:modules, "", name}]
      end
    end
  end

  describe "module_summary/1" do
    test "returns the first paragraph of the documentation" do
      assert Documentation.module_summary("GenServer") =~ ~r/\AA behaviour module[^\n]*\z/
      assert Documentation.module_summary("Not.A.Module") == nil
    end
  end

  describe "function_summary/3" do
    test "returns the documentation and the specs" do
      assert %{summary: "Returns a list where each element" <> _, spec: spec} =
               Documentation.function_summary("Enum", "map", 2)

      assert spec == "@spec map(t(), (element() -> any())) :: list()"
      assert %{spec: "@spec pop(" <> _} = Documentation.function_summary("Keyword", "pop", 2)

      assert %{spec: "@spec keyfind(" <> _} =
               Documentation.function_summary(":lists", "keyfind", 3)

      assert %{spec: "@spec list_to_binary(" <> _} =
               Documentation.function_summary(":erlang", "list_to_binary", 1)
    end

    test "returns the documentation of the callback for a function without its own" do
      assert %{summary: "Invoked to handle synchronous" <> _, spec: "@spec handle_call(" <> _} =
               Documentation.function_summary("Engine.Build", "handle_call", 3)
    end

    test "returns nothing for a function that does not exist" do
      assert Documentation.function_summary("Not.A.Module", "map", 2) == nil
      assert Documentation.function_summary("Enum", "map", 9) == %{summary: nil, spec: nil}
    end
  end

  describe "complete/1 after a variable" do
    setup do
      patch(Cache, :fetch_formatter, :error)
      :ok
    end

    @tag :tmp_dir
    test "returns the fields of a compiled struct with the types of its t type", %{
      tmp_dir: tmp_dir
    } do
      # the types are read from the debug info of a beam on the code path
      options = Code.compiler_options()
      Code.compiler_options(debug_info: true)
      on_exit(fn -> Code.compiler_options(options) end)

      [{module, beam}] =
        quiet(:stderr, fn ->
          Code.compile_string(~q<
            defmodule Project.Ticket do
              defstruct [:title, :assignee]
              @type t :: %__MODULE__{title: String.t(), assignee: Project.User.t() | nil}
            end
          >)
        end)

      File.write!(Path.join(tmp_dir, "#{module}.beam"), beam)
      true = Code.append_path(tmp_dir)
      on_exit(fn -> Code.delete_path(tmp_dir) end)

      {fields, []} = complete("ticket = %Project.Ticket{}\nticket.|")

      assert Enum.sort_by(fields, & &1.name) == [
               %Candidate.StructField{
                 name: "assignee",
                 origin: "Project.Ticket",
                 call?: true,
                 type_spec: "Project.User.t() | nil"
               },
               %Candidate.StructField{
                 name: "title",
                 origin: "Project.Ticket",
                 call?: true,
                 type_spec: "String.t()"
               }
             ]
    end

    test "returns no fields for a module without a struct" do
      assert complete("value = %Enum{}\nvalue.|") == {[], []}
    end

    test "returns the fields of a struct that is not compiled" do
      assert ["name", "items"] =
               field_names(~q<
                 defmodule Cart do
                   defstruct [:name, items: []]

                   def run(%__MODULE__{} = cart), do: cart.^
                 end
               >)
    end

    test "returns the fields of a value by how it is bound" do
      for code <- [
            "uri = URI.parse(url)\nuri.^",
            "{:ok, uri} = URI.new(url)\nuri.^",
            "uri = url |> URI.parse()\nuri.^",
            "uri = %URI{port: 1}\nuri = %{uri | port: 2}\nuri.^",
            "%URI{} = uri = url\nuri.^",
            "[uri | _] = [%URI{}]\nuri.^",
            "for uri <- [%URI{}] do\nuri.^",
            "with {:ok, uri} <- URI.new(url) do\nuri.^",
            "case URI.new(url) do\n{:ok, uri} when url != 1 -> uri.^",
            "case url do\n%URI{} when url != 1 -> url.^",
            "fn x, %URI{} = uri when x != 1 -> uri.^",
            "%{uri: uri} = %{uri: %URI{}}\nuri.^",
            "%{typed, uri: uri} = %{uri: %URI{}}\nuri.^",
            "options = %{uri: %URI{}}\noptions.uri.^"
          ] do
        names = field_names("defmodule Cart do\ndef run(url) do\n#{code}")
        assert "host" in names, "expected the fields of a URI after:\n#{code}"
      end
    end

    test "returns the fields of the types in the specs of the document" do
      source = ~q<
        defmodule Cart do
          @type t :: %{uri: URI.t(), id: integer}

          @spec run(t, {:ok, URI.t()}) :: t
          def run(cart, {:ok, other}) do
            CODE
          end

          @spec new() :: t
          def new, do: %{}
        end
      >

      names = fn code -> source |> String.replace("CODE", code) |> field_names() end

      assert names.("cart.^") == ["uri", "id"]
      assert "host" in names.("cart.uri.^")
      assert "host" in names.("other.^")
      assert "host" in names.("new().uri.^")
      assert "host" in names.("URI.parse(1).^")
    end

    test "returns the fields of an attribute and of a rescued exception" do
      source = fn code -> "defmodule Cart do\n@limits %{items: 1}\ndef run do\n#{code}" end

      assert field_names(source.("@limits.^")) == ["items"]

      assert "message" in field_names(
               source.("try do\n1\nrescue\nerror in ArgumentError -> error.^")
             )
    end

    test "returns the fields of a function result taken from its arguments" do
      for call <- [
            "hd([%URI{}])",
            "elem({1, %URI{}}, 1)",
            "elem(put_elem({1, 2}, 1, %URI{}), 1)",
            "Map.get(%{uri: %URI{}}, :uri)",
            "Map.put(%{}, :uri, %URI{}).uri",
            ":maps.get(:uri, %{uri: %URI{}})",
            "Map.fetch!(%{uri: %URI{}}, :uri)",
            "put_in(%URI{}.port, 1)"
          ] do
        assert "host" in field_names("uri = #{call}\nuri.^"), "expected the fields of #{call}"
      end
    end

    test "returns the keys of a map after a function changed it" do
      for {call, keys} <- [
            {"Map.put(%{id: 1}, :name, 2)", ["id", "name"]},
            {"Map.put_new_lazy(%{id: 1}, :name, fn -> 2 end)", ["id", "name"]},
            {"Map.update!(%{id: 1}, :id, & &1)", ["id"]},
            {"Map.delete(%{id: 1, name: 2}, :id)", ["name"]},
            {"Map.put(unknown, :name, 2)", ["name"]},
            {"%{unknown | name: 2}", ["name"]}
          ] do
        assert Enum.sort(field_names("map = #{call}\nmap.^")) == keys, "expected keys of #{call}"
      end

      assert "host" in field_names("map = Map.from_struct(%URI{})\nmap.^")
    end

    test "returns the fields of the value of a block, a sigil and a range" do
      for {code, field} <- [
            {"case url do\n1 -> %URI{}\n_ -> nil\nend", "host"},
            {"case {:ok, %URI{}} do\n{:ok, found} -> found\nend", "host"},
            {"if url do\n%{host: 1}\nelse\n%{port: 1}\nend", "port"},
            {"cond do\nurl -> %URI{}\nend", "host"},
            {"with {:ok, found} <- URI.new(url) do\nfound\nend", "host"},
            {"try do\n%URI{}\nrescue\n_ -> nil\nend", "host"},
            {"(\nfound = %URI{}\nfound\n)", "host"},
            {"~D[2020-01-01]", "calendar"},
            {"1..10//2", "step"},
            {"__ENV__", "module"}
          ] do
        assert field in field_names("value = #{code}\nvalue.^"),
               "expected the fields of:\n#{code}"
      end
    end

    test "returns the fields from a guard or an earlier use of the variable" do
      for {code, field} <- [
            {"fn uri when is_struct(uri, URI) -> uri.^", "host"},
            {"end\ndef show(uri) when is_struct(uri, URI) do\nuri.^", "host"},
            {"fn error when is_exception(error, KeyError) -> error.^", "term"},
            {"fn map when is_map_key(map, :name) -> map.^", "name"},
            {"fn map when map.kind == 1 -> map.^", "kind"},
            {"fn map when is_struct(map.uri, URI) -> map.uri.^", "host"},
            {"case url do\nuri when is_struct(uri, URI) -> uri.^", "host"},
            {"with uri when is_struct(uri, URI) <- url do\nuri.^", "host"},
            {"cond do\nis_struct(url, URI) -> url.^", "host"},
            {"if is_nil(url.host), do: url.^", "host"},
            {"send(url.owner.pid, url.owner.^", "pid"}
          ] do
        names = field_names("defmodule Cart do\ndef run(url) do\n#{code}")
        assert field in names, "expected #{field} after:\n#{code}"
      end
    end

    test "returns no fields of a call that is not complete" do
      for call <- [
            "Map.get(%{id: 1}, key)",
            "Map.put(%{}, :id)",
            "put_elem({1}, 0)",
            ":maps.get()",
            "elem({1}, 4)",
            "hd()",
            "case url"
          ] do
        assert field_names("value = #{call}\nvalue.^") in [[], ["id"]]
      end
    end

    test "returns the fields in a clause without a pattern" do
      assert "host" in field_names("uri = %URI{}\ncase uri do\n-> uri.^")
    end

    test "returns no fields of a variable in another function" do
      source = ~q<
        defmodule Cart do
          def run(%URI{} = value), do: value
          def show(value) when is_struct(value, URI), do: value.host
          def total(value), do: value.^
        end
      >

      assert field_names(source) == []

      assert "host" in field_names(
               "defmodule Cart do\ndef run(value) when is_struct(value, URI), do: value.^"
             )
    end

    test "returns the fields of an exception that is not compiled" do
      source =
        "defmodule Cart do\ndefexception [:reason]\ndef run(%__MODULE__{} = error), do: error.^"

      assert field_names(source) == ["__exception__", "reason"]
    end

    test "returns no fields after the variable is rebound to an unknown value" do
      assert field_names("uri = %URI{}\nuri = unknown(uri)\nuri.^") == []
    end

    test "returns the fields of a variable rebound from itself many times" do
      updates = String.duplicate("%{uri: uri} = %{uri: %{uri | port: 1}}\n", 40)
      assert "host" in field_names("uri = %URI{}\n#{updates}uri.^")
    end

    test "returns no fields of a self-referencing type" do
      source =
        "defmodule Cart do\n@type t :: t | nil\n@spec run(t) :: t\ndef run(cart) do\ncart.^"

      assert field_names(source) == []
    end

    test "returns the keys of the value that a map pattern matches" do
      for pattern <- [
            "%{ho^} = URI.parse(url)",
            "%{port: port, ho^} = URI.parse(url)",
            "{:ok, %{ho^}} = {:ok, URI.parse(url)}",
            "case URI.parse(url) do\n  %{ho^} -> :ok\nend",
            "with %{ho^} <- URI.parse(url), do: :ok",
            "settings = %{host: url}\n%{ho^} = settings"
          ] do
        {candidates, _lookups} = complete(in_function(pattern), cursor: "^")
        assert %Candidate.StructField{name: "host", call?: false} in candidates
      end
    end

    test "returns no keys in a map that is not a pattern" do
      {candidates, _lookups} = complete(in_function("%{ho^}"), cursor: "^")
      refute Enum.any?(candidates, &is_struct(&1, Candidate.StructField))
    end

    test "returns the keys of a map as atoms in the brackets" do
      for {access, keys} <- [
            {"settings[:th^]", [":theme"]},
            {"settings[:^]", [":role", ":theme"]},
            {"settings[^]", [":role", ":theme"]},
            {"URI.parse(url)[:ho^]", []},
            {"options = [limit: url, order: :asc]\noptions[:li^]", [":limit"]},
            {"options = [limit: url, order: :asc]\noptions[:^]", [":limit", ":order"]}
          ] do
        code = in_function("settings = %{theme: url, role: :admin}\n" <> access)
        {candidates, _lookups} = complete(code, cursor: "^")

        assert Enum.sort(for %Candidate.Generic{label: label} <- candidates, do: label) == keys
      end
    end

    test "returns the type of the value of each key" do
      code = in_function("settings = %{theme: \"dark\", size: 1}\nsettings.^")
      {candidates, _lookups} = complete(code, cursor: "^")

      assert %{"theme" => "binary()", "size" => "integer()"} =
               for(
                 %Candidate.MapField{} = field <- candidates,
                 into: %{},
                 do: {field.name, field.type}
               )

      code = in_function("settings = %{theme: \"dark\", size: 1}\nsettings[:^]")
      {candidates, _lookups} = complete(code, cursor: "^")

      assert %Candidate.Generic{kind: :enum_member, label: ":size", detail: "integer()"} in candidates

      {candidates, _lookups} = complete(in_function("URI.parse(url).^"), cursor: "^")

      assert %Candidate.StructField{type_spec: type} = Enum.find(candidates, &(&1.name == "port"))
      assert is_binary(type)
    end

    test "marks the variables that the argument at the cursor rejects" do
      cache = ElixirTypes.Cache.new()
      ElixirTypes.Cache.warm(cache, [String, Integer, Kernel])
      :persistent_term.put({Engine.Build, :type_options}, cache: cache)
      on_exit(fn -> :persistent_term.erase({Engine.Build, :type_options}) end)

      for {call, rejected} <- [
            {"String.upcase(^)", ["count", "settings"]},
            {"Integer.to_string(count, ^)", ["name", "settings"]},
            {"count |> Integer.to_string(^)", ["name", "settings"]},
            {"count + ^", ["name", "settings"]},
            {"to_string(^)", []},
            {"inspect(^)", []},
            {"unknown(^)", []},
            {"^", []}
          ] do
        code =
          in_function("""
          count = 1
          name = "Ada"
          settings = %{theme: url}
          #{call}
          """)

        {candidates, _lookups} = complete(code, cursor: "^")

        assert Enum.sort(
                 for(%Candidate.Variable{rejected?: true, name: name} <- candidates, do: name)
               ) == rejected
      end
    end

    test "returns the atoms that the argument at the cursor names" do
      cache = ElixirTypes.Cache.new()
      ElixirTypes.Cache.warm(cache, [String])
      :persistent_term.put({Engine.Build, :type_options}, cache: cache)
      on_exit(fn -> :persistent_term.erase({Engine.Build, :type_options}) end)

      for {call, atoms} <- [
            {"String.normalize(url, :^)", [":nfc", ":nfd", ":nfkc", ":nfkd"]},
            {"String.normalize(url, :nfk^)", [":nfkc", ":nfkd"]},
            {"String.normalize(url, ^)", [":nfc", ":nfd", ":nfkc", ":nfkd"]},
            {"url |> String.normalize(:^)", [":nfc", ":nfd", ":nfkc", ":nfkd"]},
            {"String.normalize(:^)", []},
            {"String.trim(url, :^)", []}
          ] do
        {candidates, _lookups} = complete(in_function(call), cursor: "^")
        assert Enum.sort(for %Candidate.Generic{label: label} <- candidates, do: label) == atoms
      end

      {candidates, _lookups} = complete(in_function("String.normalize(url, :^)"), cursor: "^")
      assert Enum.any?(candidates, &match?(%Candidate.Module{name: ":lists"}, &1))
    end

    test "returns the patterns of the value for the first clause of a case" do
      code = in_function("case Map.fetch(%{id: 1}, :id) do\n  ^\nend")
      {candidates, _lookups} = complete(code, cursor: "^")

      assert Enum.sort(
               for %Candidate.Generic{} = value <- candidates, do: {value.label, value.snippet}
             ) ==
               [
                 {":error ->", ":error ->\n  $1"},
                 {":error -> … {:ok, value} -> …", ":error ->\n  $1\n{:ok, ${2:value}} ->\n  $3"},
                 {"{:ok, value} ->", "{:ok, ${1:value}} ->\n  $2"}
               ]

      for {body, names} <- [
            {"case URI.new(url) do\n  ^\nend",
             ["{:error, value} ->", "{:error, value} -> … {:ok, value} -> …", "{:ok, value} ->"]},
            {"case url do\n  ^\nend", []},
            {"case 1 do\n  ^\nend", []},
            {"if elem(url, 0) == :ok do\n  case url do\n    ^\n  end\nend", []},
            {"if is_atom(url) do\n  case url do\n    ^\n  end\nend", []},
            {"case Map.fetch(%{id: 1}, :id) do\n  :error -> 1\n  ^\nend", []},
            {"Map.fetch(%{id: 1}, :id)\n^", []}
          ] do
        {candidates, _lookups} = complete(in_function(body), cursor: "^")
        assert Enum.sort(for %Candidate.Generic{label: label} <- candidates, do: label) == names
      end
    end

    test "returns the type that each variable has at the cursor" do
      code =
        in_function("""
        count = 1
        settings = %{theme: url, role: :admin}
        if url, do: (count = "one"; count)
        ^
        """)

      {candidates, _lookups} = complete(code, cursor: "^")

      assert %{"count" => "integer()", "url" => nil, "settings" => settings} =
               for(
                 %Candidate.Variable{} = variable <- candidates,
                 into: %{},
                 do: {variable.name, variable.type}
               )

      assert settings =~ "role: :admin"

      {candidates, _lookups} =
        complete(in_function("count = 1\nif count > 0, do: co^"), cursor: "^")

      assert %Candidate.Variable{type: "integer()"} = Enum.find(candidates, &(&1.name == "count"))
    end

    test "marks the variables that hold a key of the value in the brackets" do
      for {access, keys} <- [
            {"settings[^]", ["field", "role"]},
            {"settings[fi^]", ["field"]},
            {"field = url\nsettings[fi^]", []},
            {"options = [theme: url]\noptions[^]", ["field"]},
            {"url[^]", []},
            {"settings[:th^]", []},
            {"Map.get(settings, ^)", []}
          ] do
        code =
          in_function("""
          settings = %{theme: url, role: :admin}
          field = :theme
          role = if url, do: :role, else: :missing
          count = 1
          missing = :missing
          #{access}
          """)

        {candidates, _lookups} = complete(code, cursor: "^")

        assert Enum.sort(for %Candidate.Variable{key?: true, name: name} <- candidates, do: name) ==
                 keys
      end
    end

    test "returns only the keys after a colon in the brackets when they are known" do
      code = in_function("options = [limit: url, order: :asc]\noptions[:^]")
      {candidates, []} = complete(code, cursor: "^")
      assert Enum.sort(Enum.map(candidates, & &1.label)) == [":limit", ":order"]

      {candidates, []} = complete(in_function("url[:li^]"), cursor: "^")
      assert %Candidate.Module{name: ":lists"} = Enum.find(candidates, &(&1.name == ":lists"))
    end

    test "returns what the functions return and which ones reject the piped value" do
      cache = ElixirTypes.Cache.new()
      ElixirTypes.Cache.warm(cache, [URI])
      :persistent_term.put({Engine.Build, :type_options}, cache: cache)
      on_exit(fn -> :persistent_term.erase({Engine.Build, :type_options}) end)

      {candidates, _lookups} = complete(in_function("URI.parse(url) |> URI.^"), cursor: "^")

      metadata =
        for %Candidate.Function{} = function <- candidates,
            into: %{},
            do: {{function.name, function.arity}, function.metadata}

      assert metadata[{"append_path", 2}] == %{returns: "dynamic(%URI{path: binary()})"}
      assert metadata[{"encode", 1}] == %{returns: "binary()", rejects_piped: true}
      assert metadata[{"to_string", 1}] == %{}
      assert String.length(metadata[{"__struct__", 0}].returns) == 80

      {[parse], _lookups} = complete(in_function("URI.pars^"), cursor: "^")
      assert parse.metadata == %{returns: "dynamic(%URI{})"}
    end

    test "returns the functions of a module in a variable" do
      {candidates, lookups} = complete("module = URI\nmodule.pars^", cursor: "^")

      assert [%Candidate.Function{name: "parse", origin: "URI"}] = candidates
      assert [{:functions, "URI", "pars", _visibilities}] = lookups

      assert complete("value = nil\nvalue.^", cursor: "^") == {[], []}
    end

    test "returns the keys of an updated map with the variables" do
      {candidates, _lookups} =
        complete("defmodule Cart do\ndef run(port_key) do\nuri = %URI{}\n%{uri | por^}",
          cursor: "^"
        )

      assert %Candidate.StructField{name: "port", call?: false} in candidates
      assert %Candidate.Variable{name: "port_key"} in candidates
    end
  end

  test "prints atoms by their names" do
    assert Completion.print_atoms(["asc", "/", "a b", "Elixir.String"]) ==
             [":asc", ":/", ~S(:"a b"), "String"]
  end

  defp complete(source, opts \\ []) do
    {position, document} = pop_cursor(source, [as: :document] ++ opts)
    {:ok, env} = Env.new(project(), Ast.analyze(document), position)

    Completion.complete(%Env{env | analysis: nil})
  end

  defp in_function(body) do
    """
    defmodule Cart do
      def run(url) do
        #{body}
      end
    end
    """
  end

  defp field_names(source) do
    {fields, []} = complete(source, cursor: "^")
    Enum.map(fields, & &1.name)
  end

  defp struct_fields(source) do
    text = source |> pop_cursor(as: :document) |> elem(1) |> Document.to_string()

    quiet(:stderr, fn ->
      Code.compile_string(text)
    end)

    {fields, []} = complete(source)
    fields
  end
end
