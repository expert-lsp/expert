defmodule Expert.Integrations.SemanticMetadata.HandlersTest do
  use Expert.Test.SemanticMetadataCase, async: false

  alias Expert.CodeIntelligence.Completion
  alias Expert.CodeIntelligence.Hex
  alias Expert.EngineApi
  alias Expert.Integrations.SemanticMetadata
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Expert.Integrations.SemanticMetadata.Indexer
  alias Expert.Search.Indexer.ModuleRegistry
  alias Expert.Search.Store
  alias Expert.Test.Expert.CompletionCase
  alias Forge.Ast
  alias Forge.Completion.Candidate
  alias Forge.Document
  alias Forge.Document.Location
  alias GenLSP.Enumerations.CompletionTriggerKind
  alias GenLSP.Structures.CompletionContext
  alias GenLSP.Structures.CompletionItem
  alias GenLSP.Structures.CompletionList

  describe "completion" do
    test "sends the request of the scope at the cursor", %{project: project} do
      handler = unique_module("Request")

      put_documents(project, [
        query_document(expert: %{facets: %{completion: [{handler, :complete, 1}]}})
      ])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :complete, [request] ->
        send(test_pid, {:request, request})
        [%{label: "name", kind: :field}]
      end)

      source = """
      defmodule Example do
        import My.Query, only: [from: 2]
        alias My.Schema, as: Account

        from user in Account, where: user.na|
      end
      """

      assert %Result{
               mode: :augment,
               candidates: [%Candidate.Generic{label: "name", kind: :field}],
               incomplete?: true
             } =
               complete(project, source)

      assert_received {:request,
                       %{
                         aliases: %{[:Account] => My.Schema},
                         call: %{
                           args: [
                             {:in, _, [{:user, _, _}, {:__aliases__, _, [:Account]}]},
                             _options
                           ],
                           target: {"Elixir.My.Query", "from", 2}
                         },
                         hint: "na",
                         module: "Example",
                         semantic: %{
                           scope: {:atom, "expressions"},
                           target: {"Elixir.My.Query", "from", 2}
                         },
                         source: request_source
                       }}

      assert request_source == String.replace(source, "|", "")
    end

    test "runs the handlers of the scope at the cursor only", %{project: project} do
      handler = unique_module("Scoped")

      put_documents(project, [
        query_document(expert: %{facets: %{completion: [{handler, :complete, 1}]}})
      ])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :complete, [_request] ->
        send(test_pid, :called)
        []
      end)

      assert %Result{mode: :augment, candidates: []} =
               complete(project, "My.Query.from(user in Account, lock: user.na|")

      refute_received :called
    end

    test "matches the context of a function that an indexed module exports", %{
      project: project
    } do
      handler = unique_module("IndexedExports")
      query = unique_module("IndexedQuery")

      :ok =
        ModuleRegistry.put(
          project,
          Atom.to_string(query),
          file_path(project, "query.beam"),
          :test,
          [
            {"MACRO-from", 3}
          ]
        )

      put_documents(project, [
        [expert: %{facets: %{completion: [{handler, :complete, 1}]}}]
        |> query_document()
        |> put_in([:contexts, Access.at(0), :mfa], {query, :from, 2})
      ])

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        [%{label: "name", kind: :field}]
      end)

      source = """
      defmodule Example do
        import #{inspect(query)}
        from user in Account, where: user.na|
      end
      """

      assert %Result{
               mode: :augment,
               candidates: [%Candidate.Generic{label: "name", kind: :field}],
               incomplete?: true
             } =
               complete(project, source)

      assert [{"Returns the first non-null value.", _range}] =
               hover(project, String.replace(source, "user.na|", "coal|esce(user.name, 0)"))
    end

    test "puts the piped value first in the call arguments", %{project: project} do
      handler = unique_module("Pipe")

      put_documents(project, [
        %{
          contexts: [%{mfa: {My.Query, :where, 3}, argument: 2, scope: :expression}],
          scopes: %{
            expression: %{
              entries: [],
              data: [expert: %{facets: %{completion: [{handler, :complete, 1}]}}]
            }
          }
        }
      ])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :complete, [request] ->
        send(test_pid, {:request, request})
        [%{label: "name", kind: :field}]
      end)

      source = """
      defmodule Example do
        import My.Query, only: [where: 3]
        query |> where([user], user.na|)
      end
      """

      assert %Result{
               mode: :augment,
               candidates: [%Candidate.Generic{label: "name"}],
               incomplete?: true
             } =
               complete(project, source)

      assert_received {:request,
                       %{
                         call: %{
                           args: [
                             {:query, _, _},
                             {:__block__, _, [[{:user, _, _}]]},
                             {:user, _, [{:__cursor__, _, []}]}
                           ]
                         }
                       }}
    end

    test "completes inside a string with the text before the cursor as the hint", %{
      project: project
    } do
      handler = unique_module("String")

      put_documents(project, [
        %{
          contexts: [%{mfa: {My.Events, :subscribe, 1}, argument: 0, scope: :events}],
          scopes: %{
            events: %{
              entries: [],
              data: [expert: %{facets: %{completion: [{handler, :complete, 1}]}}]
            }
          }
        }
      ])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :complete, [request] ->
        send(test_pid, {:request, request})
        [%{label: "user.created", kind: :value}]
      end)

      assert %Result{
               mode: :augment,
               candidates: [%Candidate.Generic{label: "user.created"}],
               incomplete?: true
             } =
               complete(project, "My.Events.subscribe(\"user.cr|\")")

      assert_received {:request, %{context: :string, hint: "user.cr"}}
    end

    test "merges the scope entries and the handler items", %{project: project} do
      handler = unique_module("Merge")

      put_documents(project, [
        update_in(
          query_document(expert: %{facets: %{completion: [{handler, :complete, 1}]}}),
          [:scopes, :expressions, :entries],
          fn entries ->
            entries ++ [%{kind: :function, mfa: {My.Query.API, :nullif, 2}}]
          end
        )
      ])

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        [%{label: "context_name", kind: :field}]
      end)

      assert %Result{
               mode: :augment,
               candidates: [
                 %Candidate.Function{name: "coalesce", arity: 2},
                 %Candidate.Function{name: "nullif", arity: 2},
                 %Candidate.Generic{label: "context_name"}
               ],
               incomplete?: true
             } = complete(project, "My.Query.from(user in Account, where: |")
    end

    test "keeps the scope entries when a handler returns an empty override", %{
      project: project
    } do
      put_documents(project, [
        query_document(
          expert: %{facets: %{completion: [{unique_module("Override"), :complete, 1}]}}
        )
      ])

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        %{mode: :override, incomplete?: false, items: []}
      end)

      assert %Result{
               mode: :override,
               candidates: [%Candidate.Function{name: "coalesce", arity: 2}],
               incomplete?: true
             } =
               complete(project, "My.Query.from(user in Account, where: coa|")
    end

    test "combines the items of every completion handler of the scope", %{project: project} do
      first = unique_module("First")
      second = unique_module("Second")
      hover_provider = unique_module("Hover")

      put_documents(project, [
        query_document(
          expert: %{
            facets: %{
              completion: [{first, :complete, 1}, {second, :complete, 1}],
              hover: [{hover_provider, :provide, 1}]
            }
          }
        )
      ])

      test_pid = self()

      stub_handler_calls(fn
        ^project, ^first, :complete, [_request] ->
          [%{label: "first", kind: :field}, %{label: "shared", kind: :field}]

        ^project, ^second, :complete, [_request] ->
          %{
            mode: :override,
            incomplete?: false,
            items: [%{label: "shared", kind: :field}, %{label: "second", kind: :field}]
          }

        ^project, ^hover_provider, :provide, [_request] ->
          send(test_pid, :called_hover_handler)
          []
      end)

      assert %Result{
               mode: :override,
               candidates: [
                 %Candidate.Generic{label: "first"},
                 %Candidate.Generic{label: "shared"},
                 %Candidate.Generic{label: "shared"},
                 %Candidate.Generic{label: "second"}
               ],
               incomplete?: true
             } = complete(project, "My.Query.from(user in Account, where: value|")

      refute_received :called_hover_handler
    end

    test "combines the items of the handlers of several documents", %{project: project} do
      first = unique_module("First")
      second = unique_module("Second")

      put_documents(project, [
        query_document(expert: %{facets: %{completion: [{first, :complete, 1}]}}),
        %{
          contexts: [%{mfa: {My.Query, :from, 2}, argument: 1, scope: :options}],
          scopes: %{
            options: %{entries: [%{kind: :keyword, name: :where, value_scope: :macros}]},
            macros: %{
              entries: [],
              data: [expert: %{facets: %{completion: [{second, :complete, 1}]}}]
            }
          }
        }
      ])

      stub_handler_calls(fn
        ^project, ^first, :complete, [%{semantic: %{scope: {:atom, "expressions"}}}] ->
          [%{label: "first", kind: :field}]

        ^project, ^second, :complete, [%{semantic: %{scope: {:atom, "macros"}}}] ->
          [%{label: "second", kind: :field}]
      end)

      assert %Result{
               mode: :augment,
               candidates: [
                 %Candidate.Function{name: "coalesce"},
                 %Candidate.Generic{label: "first"},
                 %Candidate.Generic{label: "second"}
               ]
             } = complete(project, "My.Query.from(user in User, where: |)")
    end

    test "replaces the language scopes where a handler of a call overrides completion", %{
      project: project
    } do
      call = unique_module("Call")
      language = unique_module("Language")

      put_documents(project, [
        put_in(
          language_document("elixir", language),
          [:scopes, :document, :entries],
          [%{kind: :literal, value: :page}]
        ),
        query_document(expert: %{facets: %{completion: [{call, :complete, 1}]}})
      ])

      stub_handler_calls(fn
        ^project, ^call, :complete, [%{hint: "na"}] ->
          %{mode: :override, items: [%{label: "name", kind: :field}]}

        ^project, ^call, :complete, [_request] ->
          [%{label: "name", kind: :field}]

        ^project, ^language, :complete, [_request] ->
          [%{label: "node", kind: :variable}]
      end)

      assert %Result{mode: :override, candidates: [%Candidate.Generic{label: "name"}]} =
               complete(project, "My.Query.from(user in User, where: na|)")

      assert %Result{
               mode: :augment,
               candidates: [
                 %Candidate.Function{name: "coalesce"},
                 %Candidate.Generic{label: ":page"},
                 %Candidate.Generic{label: "name"},
                 %Candidate.Generic{label: "node"}
               ]
             } = complete(project, "My.Query.from(user in User, where: |)")
    end

    test "resolves with the document of the module that defines the function first", %{
      project: project
    } do
      library = unique_module("Library")
      other = unique_module("Other")

      document = fn handler ->
        %{
          contexts: [%{mfa: {library, :run, 1}, argument: 0, scope: :options}],
          scopes: %{
            options: %{
              entries: [],
              data: [expert: %{facets: %{resolve: [{handler, :resolve, 1}]}}]
            }
          }
        }
      end

      [first, second] = decode_documents([document.(other), document.(library)])

      Store.insert(
        project,
        Indexer.entries(file_path(project, "lib/a.ex"), "Elixir.A/0", first) ++
          Indexer.entries(file_path(project, "lib/b.ex"), "#{library}/0", second)
      )

      stub_handler_calls(fn _project, module, :resolve, [_request] ->
        %{entity: %{kind: :module, module: module}}
      end)

      source = "#{inspect(library)}.run(:na|me)"
      assert {:entity, {:module, ^library}, _range} = resolve(project, source)
    end

    test "keeps the items of the other handlers when one fails", %{project: project} do
      failing = unique_module("Failing")
      working = unique_module("Working")

      put_documents(project, [
        query_document(
          expert: %{facets: %{completion: [{failing, :complete, 1}, {working, :complete, 1}]}}
        )
      ])

      stub_handler_calls(fn
        _project, ^failing, :complete, [_request] ->
          raise "handler failed"

        _project, ^working, :complete, [_request] ->
          [%{label: "name", kind: :field}]
      end)

      assert %Result{
               mode: :augment,
               candidates: [
                 %Candidate.Function{name: "coalesce"},
                 %Candidate.Generic{label: "name"}
               ],
               incomplete?: true
             } =
               complete(project, "My.Query.from(user in Account, where: |")
    end

    test "ignores the result of a handler that returns an invalid item", %{project: project} do
      put_documents(project, [
        query_document(
          expert: %{facets: %{completion: [{unique_module("Invalid"), :complete, 1}]}}
        )
      ])

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        [%{label: "name", kind: :field}, %{label: :invalid}]
      end)

      assert %Result{mode: :augment, candidates: []} =
               complete(project, "My.Query.from(user in Account, where: user.na|")
    end
  end

  describe "the identifier of a request" do
    test "sends the identifier at the cursor with its range", %{project: project} do
      handler = unique_module("Identifier")

      put_documents(project, [query_document(expert: %{facets: %{hover: [{handler, :hover, 1}]}})])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :hover, [request] ->
        send(test_pid, {:request, request})
        %{contents: "Hover"}
      end)

      assert [{"Hover", _range} | _] =
               hover(project, "My.Query.from(u in Account, where: u.na|me == 1)")

      assert_received {:request,
                       %{
                         identifier: "name",
                         range: %{
                           start: %{line: 1, character: 38},
                           end: %{line: 1, character: 42}
                         }
                       }}

      hover(project, "My.Query.from(u in Account, where: :ind|ex)")

      assert_received {:request,
                       %{
                         identifier: "index",
                         range: %{
                           start: %{line: 1, character: 37},
                           end: %{line: 1, character: 42}
                         }
                       }}
    end
  end

  describe "hover" do
    test "lists handler hovers before the entry documentation", %{project: project} do
      first = unique_module("HoverFirst")
      second = unique_module("HoverSecond")

      put_documents(project, [
        query_document(expert: %{facets: %{hover: [{first, :hover, 1}, {second, :hover, 1}]}})
      ])

      stub_handler_calls(fn
        ^project, ^first, :hover, [_request] ->
          "First hover"

        ^project, ^second, :hover, [_request] ->
          nil
      end)

      source = ~s{My.Query.from(user in Account, where: "é" <> coal|esce(user.name, 0))}

      assert [{"First hover", range}, {"Returns the first non-null value.", range}] =
               hover(project, source)
    end

    test "lists the hovers of a call before the ones of its language", %{project: project} do
      call = unique_module("Call")
      language = unique_module("Language")

      put_documents(project, [
        language_document("elixir", hover: [{language, :hover, 1}]),
        query_document(expert: %{facets: %{hover: [{call, :hover, 1}]}})
      ])

      stub_handler_calls(fn
        ^project, ^call, :hover, [%{call: %{target: {"Elixir.My.Query", "from", 2}}}] ->
          "Call hover"

        ^project, ^language, :hover, [%{call: %{args: [], target: nil}}] ->
          "Language hover"
      end)

      assert [{"Call hover", range}, {"Language hover", range}] =
               hover(project, "My.Query.from(user in User, where: na|me)")

      assert [{"Language hover", _range}] = hover(project, "na|me = 1")
    end

    test "calls the resolve handlers of a call only to resolve it", %{project: project} do
      call = unique_module("Call")

      put_documents(project, [
        query_document(
          expert: %{facets: %{hover: [{call, :hover, 1}], resolve: [{call, :resolve, 1}]}}
        )
      ])

      test_pid = self()

      stub_handler_calls(fn
        ^project, ^call, :hover, [_request] -> "Call hover"
        ^project, ^call, :resolve, [_request] -> send(test_pid, :resolved)
      end)

      source = "My.Query.from(user in Account, where: coal|esce(user.name, 0))"

      assert [{"Call hover", range}, {"Returns the first non-null value.", range}] =
               hover(project, source)

      refute_received :resolved

      assert :ignore = resolve(project, source)
      assert_received :resolved
    end
  end

  describe "the sigil of a request" do
    test "sends the name, the range and the content range of the sigil", %{project: project} do
      put_documents(project, [sigil_document(hover: [{SigilHandler, :hover, 1}])])

      test_pid = self()

      stub_handler_calls(fn _project, SigilHandler, :hover, [request] ->
        send(test_pid, {:request, request})
        nil
      end)

      assert [] = hover(project, ~S{x = ~H"<p>👍🏽</p>|"m})

      assert_received {:request, %{sigil: sigil}}

      assert sigil == %{
               name: "H",
               range: %{start: %{line: 1, character: 5}, end: %{line: 1, character: 19}},
               content: %{start: %{line: 1, character: 8}, end: %{line: 1, character: 17}}
             }
    end
  end

  describe "hover where Elixir reads no identifier" do
    test "converts a handler range from codepoint columns", %{project: project} do
      put_documents(project, [sigil_document(hover: [{SigilHandler, :hover, 1}])])

      test_pid = self()

      stub_handler_calls(fn _project, SigilHandler, :hover, [request] ->
        send(test_pid, {:request, request})
        range = %{start: %{line: 3, character: 13}, end: %{line: 3, character: 19}}
        %{contents: "Renders a button.", range: range}
      end)

      source = ~S'''
      defmodule MyWeb.Page do
        def render(assigns) do
          ~H"é <.but|ton />"
        end
      end
      '''

      assert [{"Renders a button.", range}] = hover(project, source)
      assert {range.start.line, range.start.character} == {3, 12}
      assert {range.end.line, range.end.character} == {3, 18}

      assert_received {:request, %{identifier: nil, range: nil}}
    end
  end

  describe "definition" do
    setup do
      start_supervised!(Expert.Application.document_store_child_spec())
      :ok
    end

    @tag :tmp_dir
    test "returns the locations that handlers give", %{project: project, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "components.ex")
      File.write!(path, "defmodule Components do\n  def button(assigns), do: assigns\nend\n")
      put_documents(project, [sigil_document(definition: [{SigilHandler, :definition, 1}])])

      range = %{start: %{line: 2, character: 3}, end: %{line: 2, character: 3}}

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        [%{path: path, range: range}]
      end)

      source = ~S'''
      defmodule MyWeb.Page do
        def render(assigns) do
          ~H"<.but|ton />"
        end
      end
      '''

      assert [%Location{range: range} = location] = definition(project, source)
      assert Location.uri(location) == Document.Path.ensure_uri(path)
      assert {range.start.line, range.start.character} == {2, 3}
    end
  end

  describe "resolve" do
    @source ~S'''
    defmodule MyWeb.Page do
      def render(assigns) do
        ~H"<p>{forma|t(@date)}</p>"
      end
    end
    '''

    setup %{project: project} do
      put_documents(project, [sigil_document(resolve: [{SigilHandler, :resolve, 1}])])
      :ok
    end

    test "returns the entity of a handler with its range", %{project: project} do
      range = %{start: %{line: 3, character: 12}, end: %{line: 3, character: 18}}
      entity = %{kind: :function, module: MyWeb.Helpers, name: :format, arity: 1}

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        %{entity: entity, range: range}
      end)

      assert {:entity, {:call, MyWeb.Helpers, :format, 1}, resolved_range} =
               resolve(project, @source)

      assert {resolved_range.start.character, resolved_range.end.character} == {12, 18}
    end

    test "ignores an entity outside the spec", %{project: project} do
      stub_handler_calls(fn _project, _module, _function, _arguments ->
        %{entity: {:call, MyWeb.Helpers, :format, 1}}
      end)

      assert :ignore = resolve(project, @source)
    end
  end

  describe "the Elixir source that a resolve handler delegates to" do
    @source ~S'x = ~H"<p>👍🏽{My.Query.from(user in Account, where: coal|esce(user.name, 0))}</p>"'

    setup do
      start_supervised!(Expert.Application.document_store_child_spec())
      :ok
    end

    test "has the hovers of its calls at their range in the document", %{project: project} do
      call = unique_module("Call")

      put_documents(project, [
        sigil_document(resolve: [{SigilHandler, :resolve, 1}]),
        query_document(expert: %{facets: %{hover: [{call, :hover, 1}]}})
      ])

      stub_handler_calls(fn
        _project, SigilHandler, :resolve, [request] -> delegate_code(request)
        _project, ^call, :hover, [%{language_id: "elixir"}] -> "Call hover"
      end)

      assert [{"Call hover", range}, {"Returns the first non-null value.", range}] =
               hover(project, @source)

      assert {range.start.character, range.end.character} == {51, 59}
    end

    test "is read where Elixir reads a comment or a string", %{project: project} do
      put_documents(project, [query_document()])
      tag = "<%= My.Query.from(user in Account, where: coal|esce(user.name, 0)) %>"

      assert [{"Returns the first non-null value.", _range}] =
               hover(project, "# Heading " <> tag, document: file_uri(project, "lib/page.eex"))

      assert [{"Returns the first non-null value.", _range}] =
               hover(project, "\"" <> tag <> "\"", document: file_uri(project, "lib/page.eex"))
    end

    @tag :tmp_dir
    test "has the definitions of its calls", %{project: project, tmp_dir: tmp_dir} do
      call = unique_module("Call")
      path = Path.join(tmp_dir, "api.ex")
      File.write!(path, "defmodule My.Query.API do\n  def coalesce(a, b), do: a || b\nend\n")

      put_documents(project, [
        sigil_document(resolve: [{SigilHandler, :resolve, 1}]),
        query_document(expert: %{facets: %{definition: [{call, :definition, 1}]}})
      ])

      range = %{start: %{line: 2, character: 7}, end: %{line: 2, character: 15}}

      stub_handler_calls(fn
        _project, SigilHandler, :resolve, [request] -> delegate_code(request)
        _project, ^call, :definition, [_request] -> [%{path: path, range: range}]
      end)

      assert [%Location{} = location] = definition(project, @source)
      assert Location.uri(location) == Document.Path.ensure_uri(path)
    end

    test "resolves with the handlers of its calls at their range in the document", %{
      project: project
    } do
      call = unique_module("Call")
      entity = %{kind: :function, module: My.Query.API, name: :coalesce, arity: 2}

      put_documents(project, [
        sigil_document(resolve: [{SigilHandler, :resolve, 1}]),
        query_document(expert: %{facets: %{resolve: [{call, :resolve, 1}]}})
      ])

      stub_handler_calls(fn
        _project, SigilHandler, :resolve, [request] -> delegate_code(request)
        _project, ^call, :resolve, [_request] -> %{entity: entity}
      end)

      assert {:entity, {:call, My.Query.API, :coalesce, 2}, range} = resolve(project, @source)
      assert {range.start.character, range.end.character} == {51, 59}
    end

    test "has the signatures of its calls", %{project: project} do
      call = unique_module("Call")

      put_documents(project, [
        sigil_document(resolve: [{SigilHandler, :resolve, 1}]),
        query_document(expert: %{facets: %{signature_help: [{call, :signatures, 1}]}})
      ])

      stub_handler_calls(fn
        _project, SigilHandler, :resolve, [request] -> delegate_code(request)
        _project, ^call, :signatures, [_request] -> [%{label: "coalesce(value, fallback)"}]
      end)

      assert [%{label: "coalesce(value, fallback)"}] = signature_help(project, @source)
    end

    test "is left to Elixir where no handler of its calls resolves", %{project: project} do
      put_documents(project, [sigil_document(resolve: [{SigilHandler, :resolve, 1}])])

      stub_handler_calls(fn _project, SigilHandler, :resolve, [request] ->
        delegate_code(request)
      end)

      assert {:delegate, %Ast.Analysis{document: delegated}, position} = resolve(project, @source)
      refute Document.to_string(delegated) =~ "~H"
      assert position.character == 56
    end

    test "is the document that Elixir reads signatures from", %{project: project} do
      put_documents(project, [sigil_document(resolve: [{SigilHandler, :resolve, 1}])])

      stub_handler_calls(fn _project, SigilHandler, :resolve, [request] ->
        delegate_code(request)
      end)

      assert {%Document{} = delegated, position} = delegated_source(project, @source)
      refute Document.to_string(delegated) =~ "~H"
      assert position.character == 56
      assert nil == delegated_source(project, "My.Query.from(user in Account, where: |)")
    end

    test "is the code of the tags of an EEx template", %{project: project} do
      put_documents(project, [query_document()])
      source = "<p>é</p><%= My.Query.from(user in Account, where: coal|esce(user.name, 0)) %>"

      assert [{"Returns the first non-null value.", range}] =
               hover(project, source, document: file_uri(project, "lib/page.eex"))

      assert {range.start.character, range.end.character} == {51, 59}
    end

    test "is not delegated again", %{project: project} do
      handler = unique_module("Delegating")
      put_documents(project, [language_document("elixir", resolve: [{handler, :resolve, 1}])])

      test_pid = self()

      stub_handler_calls(fn _project, ^handler, :resolve, [request] ->
        send(test_pid, :called)
        %{delegate: %{source: request.source}}
      end)

      assert {:delegate, _delegated, _position} = resolve(project, "fo|o")

      assert_received :called
      assert_received :called
      refute_received :called
    end

    # Keeps the code of the template at its codepoint columns, as a handler of the sigil does.
    defp delegate_code(%{source: source}) do
      blank = &String.duplicate(" ", length(String.to_charlist(&1)))
      %{delegate: %{source: String.replace(source, [~S(~H"<p>👍🏽{), ~S(}</p>")], blank)}}
    end
  end

  describe "a document that a module defines a function from" do
    setup %{project: project, tmp_dir: tmp_dir} do
      template = Path.join(tmp_dir, "hello.eex")

      source_path = Path.join(tmp_dir, "mailer.ex")

      metadata = %{
        "module" => "Elixir.My.Mailer",
        "beam_path" => Path.join(tmp_dir, "Elixir.My.Mailer.beam"),
        "attributes" => [{"external_resource", template}],
        "definitions" => [{{"hello", 1}, "def", [{"line", 5}, {"file", {template, 0}}], ""}]
      }

      environment = %{
        aliases: %{["Query"] => "Elixir.My.Query", ["String"] => "Elixir.My.Query"},
        imports: [{"Elixir.String", "upcase", 1}],
        function: {"hello", 1}
      }

      File.write!(
        Path.join(tmp_dir, "Elixir.My.Mailer.expert_info"),
        :erlang.term_to_binary(%{
          Forge.Path.normalize(source_path) => %{calls: [], environments: []},
          Forge.Path.normalize(template) => %{calls: [], environments: [environment]}
        })
      )

      Store.insert(project, Indexer.index(project, "", [], metadata, source_path))

      {:ok, template: Document.Path.to_uri(template), environment: environment}
    end

    @tag :tmp_dir
    test "sends the module, the function and the environment that the compiler read it in", %{
      project: project,
      template: template,
      environment: environment
    } do
      handler = unique_module("Template")
      put_documents(project, [language_document("eex", hover: [{handler, :hover, 1}])])
      test_pid = self()

      stub_handler_calls(fn _project, ^handler, :hover, [request] ->
        send(test_pid, {:request, request})
        nil
      end)

      assert [] = hover(project, "<p>|</p>", document: template)
      assert_received {:request, request}
      assert request.environments == [Map.put(environment, :module, "Elixir.My.Mailer")]

      assert [] = hover(project, "<p>|</p>", document: file_uri(project, "lib/other.eex"))
      assert_received {:request, %{environments: []}}
    end
  end

  describe "documents at the cursor" do
    test "reads only the documents whose contexts can apply", %{project: project} do
      query = query_document([])
      template = language_document("eex", unique_module("Template"))
      sigil = sigil_document(SigilHandler)

      other = %{
        contexts: [%{mfa: {My.Other, :run, 1}, argument: 0, scope: :options}],
        scopes: %{options: %{entries: []}}
      }

      put_documents(project, [query, template, sigil, other])
      env = env(project, "My.Query.from(user in User, where: |)")

      assert {:ok, documents, _cursor_path} =
               SemanticMetadata.documents_at(project, env.analysis, env.position)

      assert Enum.sort(for {_key, document} <- documents, do: document) ==
               Enum.sort(decode_documents([query, sigil]))
    end

    test "reads a module that is indexed from two directories once", %{project: project} do
      [document] = decode_documents([query_document()])

      for path <- ["lib/a.ex", "lib/b.ex"] do
        Store.insert(
          project,
          Indexer.entries(file_path(project, path), "Elixir.My.Query/0", document)
        )
      end

      env = env(project, "My.Query.from(user in User, where: |)")

      assert {:ok, [{"Elixir.My.Query/0", _document}], _cursor_path} =
               SemanticMetadata.documents_at(project, env.analysis, env.position)
    end

    test "reads Expert's own documents for the language of the document", %{project: project} do
      env = env(project, "<%= fo| %>", document: file_uri(project, "lib/page.eex"))

      assert {:ok, documents, _cursor_path} =
               SemanticMetadata.documents_at(project, env.analysis, env.position)

      assert [{_key, document}] = documents
      assert document == Expert.Integrations.EEx.document()
    end

    test "has no scope in a comment", %{project: project} do
      put_documents(project, [query_document([])])

      assert %Result{mode: :augment, candidates: []} =
               complete(project, "# My.Query.from(user in User, where: |)")
    end
  end

  describe "references" do
    setup do
      start_supervised!(Expert.Application.document_store_child_spec())
      :ok
    end

    @tag :tmp_dir
    test "sends handlers the calls to their contexts grouped by file", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "router.ex")
      source = ~s(My.Router.get "/", PageController, :index\nMy.Router.get "/a", Page, :show\n)
      File.write!(path, source)
      index_source(project, path, source)
      handler = unique_module("References")
      put_documents(project, [references_document(handler)])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :references, [request] ->
        send(test_pid, {:request, request})
        range = %{start: %{line: 1, character: 20}, end: %{line: 1, character: 34}}
        [%{path: path, range: range}]
      end)

      assert [%Location{range: range} = location] =
               SemanticMetadata.references(project, {:module, MyWeb.PageController})

      assert Location.uri(location) == Document.Path.ensure_uri(path)
      assert {range.start.character, range.end.character} == {20, 34}

      assert_received {:request,
                       %{
                         entity: %{kind: :module, module: MyWeb.PageController},
                         files: [%{path: request_path, calls: calls}]
                       }}

      assert Forge.Path.normalize(request_path) == Forge.Path.normalize(path)

      assert [%{position: %{line: 1}}, %{position: %{line: 2}}] = calls
      assert Enum.all?(calls, &(&1.target == {"Elixir.My.Router", "get", 3}))
    end

    test "calls no handler when no file calls the functions of its contexts", %{
      project: project
    } do
      put_documents(project, [references_document(unique_module("Unused"))])
      test_pid = self()

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        send(test_pid, :called)
      end)

      assert [] = SemanticMetadata.references(project, {:module, MyWeb.Page})
      refute_received :called
    end

    test "sends handlers the files that modules define functions from and the open ones", %{
      project: project
    } do
      path = file_path(project, "page.html.heex")
      File.write!(path, "<p>{MyWeb.Page.title()}</p>\n")
      handler = unique_module("TemplateReferences")

      put_documents(project, [
        %{
          contexts: [%{language_id: "phoenix-heex", scope: :markup}],
          scopes: %{markup: %{entries: []}},
          data: [expert: %{facets: %{references: [{handler, :references, 1}]}}]
        }
      ])

      environment = %{
        module: "Elixir.MyWeb.PageHTML",
        function: {"page", 1},
        aliases: %{},
        imports: []
      }

      Store.insert(project, [
        Forge.Search.Indexer.Entry.integration(
          file_path(project, "page_html.ex"),
          "semantic",
          :environment,
          Forge.Path.normalize(path),
          environment
        )
      ])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :references, [request] ->
        send(test_pid, {:request, request})
        range = %{start: %{line: 1, character: 5}, end: %{line: 1, character: 15}}

        for file <- request.files,
            file.source =~ "MyWeb.Page",
            do: %{path: file.path, range: range}
      end)

      assert [%Location{range: range} = location] =
               SemanticMetadata.references(project, {:module, MyWeb.Page})

      assert Location.uri(location) == Document.Path.ensure_uri(path)
      assert {range.start.character, range.end.character} == {5, 15}

      assert_received {:request, %{entity: %{kind: :module, module: MyWeb.Page}, files: [file]}}

      assert %{language_id: "phoenix-heex", sigils: [], environments: [^environment]} = file
      assert Forge.Path.normalize(file.path) == Forge.Path.normalize(path)
      assert file.source == "<p>{MyWeb.Page.title()}</p>\n"
      refute Map.has_key?(file, :calls)

      uri = Document.Path.ensure_uri(path)
      Document.Store.open(uri, "edited", 2, "phoenix-heex")
      assert [] == SemanticMetadata.references(project, {:module, MyWeb.Page})
      assert_received {:request, %{files: [%{source: "edited"}]}}
      Document.Store.close(uri)
      File.rm!(path)
      assert [] == SemanticMetadata.references(project, {:module, MyWeb.Page})
      refute_received {:request, _}
    end

    test "sends handlers the sigils of their contexts with the environment at each", %{
      project: project
    } do
      path = file_path(project, "card.ex")
      source = "defmodule Card do\n  import Foo\n  def card(assigns), do: ~H\"<.x />\"\nend\n"
      File.write!(path, source)
      index_source(project, path, source)
      handler = unique_module("SigilReferences")

      put_documents(project, [
        Map.put(sigil_document([]), :data,
          expert: %{facets: %{references: [{handler, :references, 1}]}}
        )
      ])

      patch(EngineApi, :cursor_env, fn _project, _document, _position ->
        %{module: "Elixir.Card", aliases: %{}, imports: []}
      end)

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :references, [request] ->
        send(test_pid, {:request, request})
        []
      end)

      assert [] = SemanticMetadata.references(project, {:module, MyWeb.Page})

      assert_received {:request,
                       %{files: [%{path: request_path, language_id: "elixir", sigils: [sigil]}]}}

      assert Forge.Path.normalize(request_path) == Forge.Path.normalize(path)
      assert sigil.name == "H"
      assert {sigil.content.start.line, sigil.content.start.character} == {3, 29}

      assert sigil.environment == %{module: "Elixir.Card", aliases: %{}, imports: []}
    end

    test "calls no handler without a document that registers one", %{project: project} do
      put_documents(project, [sigil_document(resolve: [{SigilHandler, :resolve, 1}])])
      test_pid = self()

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        send(test_pid, :called)
      end)

      assert [] = SemanticMetadata.references(project, {:module, MyWeb.Page})
      refute_received :called
    end

    test "sends a call as a macro when its module exports that macro", %{project: project} do
      handler = unique_module("MacroReferences")
      module = unique_module("Router")

      :ok =
        ModuleRegistry.put(
          project,
          Atom.to_string(module),
          file_path(project, "router.beam"),
          :test,
          [
            {"MACRO-get", 4}
          ]
        )

      index_source(
        project,
        file_path(project, "router.ex"),
        ~s(My.Router.get "/", PageController, :index\n)
      )

      put_documents(project, [references_document(handler)])

      test_pid = self()

      stub_handler_calls(fn ^project, ^handler, :references, [request] ->
        send(test_pid, {:entity, request.entity})
        []
      end)

      SemanticMetadata.references(project, {:call, module, :get, 3})
      SemanticMetadata.references(project, {:call, module, :get, 4})

      assert_received {:entity, %{kind: :macro, module: ^module, name: :get, arity: 3}}
      assert_received {:entity, %{kind: :function, module: ^module, name: :get, arity: 4}}
    end
  end

  describe "signature help" do
    test "returns the signatures of every handler of the scope", %{project: project} do
      first = unique_module("SignatureFirst")
      second = unique_module("SignatureSecond")

      put_documents(project, [
        query_document(
          expert: %{
            facets: %{signature_help: [{first, :signatures, 1}, {second, :signatures, 1}]}
          }
        )
      ])

      test_pid = self()

      stub_handler_calls(fn
        ^project, ^first, :signatures, [request] ->
          send(test_pid, {:request, request})

          [
            %{
              label: "coalesce(value, fallback)",
              parameters: ["value", "fallback"],
              doc: "Docs",
              active_parameter: 1
            }
          ]

        ^project, ^second, :signatures, [_request] ->
          [%{label: "nullif(left, right)", parameters: ["left", "right"]}]
      end)

      assert [
               %{
                 label: "coalesce(value, fallback)",
                 parameters: ["value", "fallback"],
                 doc: "Docs",
                 active_parameter: 1
               },
               %{
                 label: "nullif(left, right)",
                 parameters: ["left", "right"],
                 doc: nil,
                 active_parameter: nil
               }
             ] =
               signature_help(
                 project,
                 "My.Query.from(user in Account, where: coalesce(user.name, |"
               )

      assert_received {:request, %{semantic: %{scope: {:atom, "expressions"}}} = request}
      refute Map.has_key?(request, :active_argument)
    end

    test "ignores the signatures of a handler with an active parameter out of range", %{
      project: project
    } do
      handler = unique_module("SignatureActive")

      put_documents(project, [
        query_document(expert: %{facets: %{signature_help: [{handler, :signatures, 1}]}})
      ])

      stub_handler_calls(fn _project, ^handler, :signatures, [_request] ->
        [%{label: "coalesce(value)", parameters: ["value"], active_parameter: 1}]
      end)

      assert [] = signature_help(project, "My.Query.from(user in Account, where: coalesce(|")
    end
  end

  describe "completion through Expert" do
    setup do
      patch(EngineApi, :complete, {[], []})
      patch(EngineApi, :project_apps, [])
      patch(Hex, :project_file?, false)
      :ok
    end

    test "sends the imports at the cursor to a sigil handler", %{project: project} do
      put_documents(project, [sigil_document(SigilHandler)])

      test_pid = self()

      stub_handler_calls(fn _project, SigilHandler, :complete, [request] ->
        send(test_pid, {:request, request})

        %{mode: :override, incomplete?: false, items: [%{label: "button", kind: :function}]}
      end)

      source = ~S'''
      defmodule MyWeb.Page do
        import Enum, only: [map: 2]

        def render(assigns) do
          ~H"<.bu|"
        end
      end
      '''

      assert [%CompletionItem{label: "button"}] =
               CompletionCase.complete(project, source, path: "lib/page.ex")

      assert_received {:request, %{imports: imports}}
      assert {Enum, "map", 2} in imports
    end

    test "completes EEx templates with Expert's handler", %{project: project} do
      put_documents(project, [query_document([])])

      source = "<% import My.Query, only: [from: 2] %>\n<%= from user in User, where: coal| %>"
      uri = file_uri(project, "lib/query.eex")

      assert %CompletionList{
               items: [
                 %CompletionItem{
                   label: "coalesce(arg1, arg2)",
                   documentation: %{value: "Returns the first non-null value."},
                   text_edit: %Document.Changes{document: %Document{uri: ^uri}}
                 }
               ],
               is_incomplete: true
             } = CompletionCase.complete(project, source, path: "lib/query.eex", as_list: false)
    end

    test "completes the EEx tag after a comment tag on its line", %{project: project} do
      put_documents(project, [query_document([])])

      source =
        "<% import My.Query, only: [from: 2] %>\n<% # users %><%= from user in User, where: coal| %>"

      assert [%CompletionItem{label: "coalesce(arg1, arg2)"}] =
               CompletionCase.complete(project, source, path: "lib/query.eex")
    end

    test "completes the EEx tag on a line that Elixir reads as a comment", %{project: project} do
      put_documents(project, [query_document([])])
      source = "# users <%= My.Query.from(user in User, where: coal| %>"

      assert [%CompletionItem{label: "coalesce(arg1, arg2)"}] =
               CompletionCase.complete(project, source, path: "lib/query.eex")
    end

    test "follows a handler delegation only once", %{project: project} do
      handler = unique_module("Delegating")

      put_documents(project, [language_document("elixir", handler)])

      test_pid = self()

      stub_handler_calls(fn _project, ^handler, :complete, [request] ->
        send(test_pid, :called)
        %{delegate: %{source: request.source}}
      end)

      CompletionCase.complete(project, "foo|", path: "lib/delegating.ex")

      assert_received :called
      assert_received :called
      refute_received :called
    end

    test "sends the editor the range of a delegated edit in UTF-16", %{project: project} do
      put_documents(project, [
        language_document("eex", unique_module("Template")),
        query_document([])
      ])

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        %{delegate: %{source: "             My.Query.from(user in User, where: coal ; "}}
      end)

      line = "<p>🎸🎸</p><%= My.Query.from(user in User, where: coal %>"
      document = Document.new(file_uri(project, "lib/query.eex"), line, 1)
      prefix = "<p>🎸🎸</p><%= My.Query.from(user in User, where: coal"
      utf16 = prefix |> :unicode.characters_to_binary(:utf8, :utf16) |> byte_size() |> div(2)
      lsp_position = %GenLSP.Structures.Position{line: 0, character: utf16}
      {:ok, position} = Expert.Protocol.Conversions.to_elixir(lsp_position, document)

      assert %CompletionList{items: [%CompletionItem{} = item]} =
               Completion.complete(
                 project,
                 Ast.analyze(document),
                 position,
                 %CompletionContext{trigger_kind: CompletionTriggerKind.invoked()}
               )

      assert {:ok, %GenLSP.Structures.TextEdit{range: range}} =
               Expert.Protocol.Convert.to_lsp(item.text_edit)

      assert {range.start.character, range.end.character} == {utf16 - 4, utf16}
    end

    test "returns no items where a handler overrides completion with no items", %{
      project: project
    } do
      put_documents(project, [language_document("eex", unique_module("Template"))])
      patch(EngineApi, :complete, {[%Candidate.Generic{label: "ordinary"}], []})

      stub_handler_calls(fn _project, _module, _function, _arguments ->
        %{mode: :override, incomplete?: false, items: []}
      end)

      assert [] = CompletionCase.complete(project, "text|", path: "lib/query.eex")
    end

    test "keeps the list incomplete where a handler has no items yet", %{project: project} do
      put_documents(project, [language_document("elixir", unique_module("Later"))])
      patch(EngineApi, :complete, {[%Candidate.Generic{label: "ordinary"}], []})

      stub_handler_calls(fn _project, _module, _function, _arguments -> [] end)

      assert %CompletionList{items: [%CompletionItem{label: "ordinary"}], is_incomplete: true} =
               CompletionCase.complete(project, "foo|", path: "lib/later.ex", as_list: false)
    end

    test "replaces the range that a handler item gives", %{project: project} do
      put_documents(project, [sigil_document(SigilHandler)])

      stub_handler_calls(fn _project, SigilHandler, :complete, [request] ->
        %{line: line, character: character} = request.position

        range = %{
          start: %{line: line, character: character - 2},
          end: %{line: line, character: character}
        }

        %{
          mode: :override,
          incomplete?: false,
          items: [%{label: "button", kind: :function, range: range}]
        }
      end)

      source = ~S'''
      defmodule MyWeb.Page do
        def render(assigns) do
          ~H"<.bu|"
        end
      end
      '''

      {position, _document} = pop_cursor(source, as: :document)

      assert [%CompletionItem{label: "button", text_edit: changes}] =
               CompletionCase.complete(project, source, path: "lib/page.ex")

      assert %Document.Changes{edits: %Document.Edit{text: "button", range: range}} = changes
      assert {range.start.line, range.start.character} == {position.line, position.character - 2}
      assert {range.end.line, range.end.character} == {position.line, position.character}
    end
  end

  defp stub_handler_calls(stub) do
    patch(EngineApi, :call_handler, fn project, {module, function}, request ->
      stub.(project, String.to_atom(module), String.to_atom(function), [request])
    end)
  end

  defp language_document(language_id, facets) when is_list(facets) do
    %{
      contexts: [%{language_id: language_id, scope: :document}],
      scopes: %{document: %{entries: [], data: [expert: %{facets: Map.new(facets)}]}}
    }
  end

  defp language_document(language_id, handler),
    do: language_document(language_id, completion: [{handler, :complete, 1}])

  defp sigil_document(facets) when is_list(facets) do
    %{
      contexts: [%{sigil: "H", scope: :markup}],
      scopes: %{markup: %{entries: [], data: [expert: %{facets: Map.new(facets)}]}}
    }
  end

  defp sigil_document(handler), do: sigil_document(completion: [{handler, :complete, 1}])

  defp references_document(handler) do
    %{
      contexts: [%{mfa: {My.Router, :get, 3}, argument: 1, scope: :controllers}],
      scopes: %{controllers: %{entries: []}},
      data: [expert: %{facets: %{references: [{handler, :references, 1}]}}]
    }
  end
end
