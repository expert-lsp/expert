defmodule Expert.Integrations.SemanticMetadata.CompletionTest do
  use Expert.Test.SemanticMetadataCase, async: false

  alias Engine.CodeMod.Format.Cache
  alias Expert.Integrations.SemanticMetadata.Completion.Result
  alias Forge.Completion.Candidate

  defmodule EnumUse do
    defmacro __using__(_opts) do
      quote do
        import Enum, only: [map: 2]
      end
    end
  end

  @blocks [:do, :else, :after, :rescue, :catch]

  test "completes an entry of an unknown kind as a generic item", %{project: project} do
    put_documents(project, [
      dsl_document(%{root: %{entries: [%{kind: :future_kind, mfa: {My.DSL, :value, 0}}]}})
    ])

    assert %Result{
             mode: :augment,
             candidates: [%Candidate.Generic{label: "value/0", kind: :future_kind}],
             incomplete?: true
           } =
             complete(project, "My.DSL.configure do\n  val|\nend")
  end

  test "completes the functions in the value scope of a keyword with their docs", %{
    project: project
  } do
    put_documents(project, [query_document()])

    assert %Result{
             mode: :augment,
             candidates: [
               %Candidate.Function{
                 name: "coalesce",
                 arity: 2,
                 argument_names: ["arg1", "arg2"],
                 summary: "Returns the first non-null value."
               }
             ],
             incomplete?: true
           } = complete(project, "import My.Query\nfrom user in User, where: coal|")
  end

  test "has no scope in the value of a key without a value scope", %{project: project} do
    put_documents(project, [query_document()])

    assert %Result{mode: :augment, candidates: []} =
             complete(project, "import My.Query\nfrom user in User, limit: |")
  end

  test "counts the arguments after the cursor in the arity of a call", %{
    project: project
  } do
    put_documents(project, [
      %{
        contexts: [
          %{mfa: {My.Repo, :insert, 2}, argument: 0, scope: :changesets},
          %{mfa: {My.DSL, :field, 3}, argument: 1, scope: :types}
        ],
        scopes: %{
          changesets: %{entries: [%{kind: :function, mfa: {My.Changesets, :changeset, 0}}]},
          types: %{entries: [%{kind: :literal, value: :string}]}
        }
      }
    ])

    assert labels(complete(project, "My.Repo.insert(chan|, returning: true)")) == ["changeset/0"]
    assert %Result{mode: :augment, candidates: []} = complete(project, "My.Repo.insert(chan|)")

    assert labels(complete(project, "My.DSL.field :name, :st|, default: \"\"")) == [":string"]
  end

  test "selects the scope of the innermost call", %{project: project} do
    put_documents(project, [
      %{
        contexts: [
          %{mfa: {My.DSL, :configure, 1}, block: :do, scope: :root},
          %{mfa: {My.DSL, :section, 1}, block: :do, scope: :section}
        ],
        scopes: %{
          root: %{
            entries: [
              %{kind: :function, mfa: {My.DSL, :section, 1}},
              %{kind: :function, mfa: {My.DSL, :root_value, 0}}
            ]
          },
          section: %{entries: [%{kind: :function, mfa: {My.DSL, :section_value, 0}}]}
        }
      }
    ])

    source = """
    My.DSL.configure do
      section do
        |
      end
    end
    """

    assert labels(complete(project, source)) == ["section_value/0"]
  end

  test "selects the scope of each block", %{project: project} do
    put_documents(project, [
      %{
        contexts:
          for(block <- @blocks, do: %{mfa: {My.DSL, :configure, 1}, block: block, scope: block}),
        scopes:
          Map.new(@blocks, fn block ->
            {block, %{entries: [%{kind: :function, mfa: {My.DSL, :"#{block}_value", 0}}]}}
          end)
      }
    ])

    for block <- @blocks do
      slot = fn key -> if key == block, do: "|", else: ":ok" end

      source = """
      My.DSL.configure do
        #{slot.(:do)}
      else
        #{slot.(:else)}
      rescue
        #{slot.(:rescue)}
      catch
        #{slot.(:catch)}
      after
        #{slot.(:after)}
      end
      """

      assert labels(complete(project, source)) == ["#{block}_value/0"]
    end
  end

  test "follows the value scopes of nested keys", %{project: project} do
    put_documents(project, [
      %{
        contexts: [%{mfa: {My.DSL, :configure, 1}, argument: 0, scope: :options}],
        scopes: %{
          options: %{
            entries: [
              %{kind: :keyword, name: :options, value_scope: :options},
              %{kind: :keyword, name: :mode, value_scope: :modes}
            ]
          },
          modes: %{
            entries: [%{kind: :literal, value: :open}, %{kind: :literal, value: :closed}]
          }
        }
      }
    ])

    assert labels(complete(project, "My.DSL.configure(mode: :op|)")) == [":open"]

    assert labels(complete(project, "My.DSL.configure(options: [options: [mode: :cl|]])")) ==
             [":closed"]
  end

  @tag :tmp_dir
  test "documents an entry with the docs of the function its doc references", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    module =
      register_beam!(project, tmp_dir, """
      defmodule #{inspect(unique_module("Documented"))} do
        @doc "Pointer documentation."
        def value, do: :ok
      end
      """)

    put_documents(project, [
      dsl_document(%{
        root: %{
          entries: [
            %{kind: :function, mfa: {module, :value, 0}, doc: {module, :function, :value, 0}}
          ]
        }
      })
    ])

    assert %Result{
             mode: :augment,
             candidates: [%Candidate.Function{summary: "Pointer documentation."}],
             incomplete?: true
           } =
             complete(project, "My.DSL.configure do\n  val|\nend")

    refute :code.is_loaded(module)
  end

  @tag :tmp_dir
  test "names the arguments of a function entry from its docs", %{
    project: project,
    tmp_dir: tmp_dir
  } do
    module =
      register_beam!(project, tmp_dir, """
      defmodule #{inspect(unique_module("Arguments"))} do
        @doc deprecated: "Use another function."
        def value(name, opts \\\\ []), do: {name, opts}
      end
      """)

    put_documents(project, [
      dsl_document(%{root: %{entries: [%{kind: :function, mfa: {module, :value, 2}}]}})
    ])

    assert %Result{mode: :augment, candidates: [%Candidate.Function{} = candidate]} =
             complete(project, "My.DSL.configure do\n  val|\nend")

    assert candidate.argument_names == ["name", "opts"]
    assert candidate.metadata.deprecated == "Use another function."
  end

  test "completes a macro entry without parentheses as the formatter writes it", %{
    project: project
  } do
    patch(Cache, :fetch_formatter, fn _project, _path ->
      {:ok, nil, [locals_without_parens: [value: 1]]}
    end)

    put_documents(project, [
      dsl_document(%{root: %{entries: [%{kind: :macro, mfa: {My.DSL, :value, 1}}]}})
    ])

    assert %Result{candidates: [%Candidate.Macro{name: "value", parens?: false}]} =
             complete(project, "My.DSL.configure do\n  val|\nend")
  end

  describe "a context of an imported function" do
    setup %{project: project} do
      put_documents(project, [
        %{
          contexts: [%{mfa: {Enum, :map, 2}, argument: 1, scope: :mapper}],
          scopes: %{
            mapper: %{entries: [%{kind: :function, mfa: {My.Mapper, :scope_value, 0}}]}
          }
        }
      ])
    end

    for {directive, declaration} <- [
          import: "import Enum, only: [map: 2]",
          use: "use #{inspect(EnumUse)}"
        ] do
      test "applies after #{directive} in the same function", %{project: project} do
        source = imported_source(unquote(declaration), inside: "map([], scope_val|)")

        assert labels(complete(project, source)) == ["scope_value/0"]
      end

      test "applies only after #{directive}", %{project: project} do
        source = imported_source(unquote(declaration), before: "map([], scope_val|)")

        assert %Result{mode: :augment, candidates: []} = complete(project, source)
      end

      test "applies only in the function with #{directive}", %{project: project} do
        source = imported_source(unquote(declaration), sibling: "map([], scope_val|)")

        assert %Result{mode: :augment, candidates: []} = complete(project, source)
      end
    end
  end

  defp imported_source(declaration, [{location, code}]) do
    slot = fn slot -> if slot == location, do: code, else: ":ok" end

    """
    defmodule ScopeExample do
      def foo do
        #{slot.(:before)}
        #{declaration}
        #{slot.(:inside)}
      end

      def bar do
        #{slot.(:sibling)}
      end
    end
    """
  end

  test "selects the scope of an argument that is still empty", %{project: project} do
    put_documents(project, [
      query_document(),
      %{
        contexts: [%{mfa: {My.DSL, :configure, 1}, argument: 0, scope: :options}],
        scopes: %{options: %{entries: [%{kind: :keyword, name: :mode}]}}
      }
    ])

    assert labels(complete(project, "My.Query.from(User, |)")) == ["limit", "where"]
    assert labels(complete(project, "My.Query.from(User,\n  |\n)")) == ["limit", "where"]
    assert labels(complete(project, "query |> My.Query.from(|)")) == ["limit", "where"]
    assert labels(complete(project, "My.DSL.configure(|)")) == ["mode"]
  end

  test "completes every entry in the first argument of a local call", %{project: project} do
    put_documents(project, [
      %{
        contexts: [%{mfa: {Enum, :count, 1}, argument: 0, scope: :sources}],
        scopes: %{sources: %{entries: [%{kind: :literal, value: :users}]}}
      }
    ])

    source = fn call ->
      """
      defmodule ScopeExample do
        import Enum, only: [count: 1]

        def foo do
          #{call}
        end
      end
      """
    end

    assert labels(complete(project, source.("count(|"))) == [":users"]
    assert labels(complete(project, source.("count |"))) == [":users"]
  end

  test "leaves out the keys that the list at the cursor already has", %{project: project} do
    put_documents(project, [
      %{
        contexts: [%{mfa: {My.DSL, :configure, 1}, argument: 0, scope: :options}],
        scopes: %{
          options: %{
            entries: [
              %{kind: :keyword, name: :options, value_scope: :options},
              %{kind: :keyword, name: :mode}
            ]
          }
        }
      }
    ])

    assert labels(complete(project, "My.DSL.configure(mode: :open, options: [m|])")) == ["mode"]

    assert %Result{mode: :augment, candidates: []} =
             complete(project, "My.DSL.configure(options: [mode: :open, m|])")
  end

  test "selects the scope of an argument under a key named like a block", %{project: project} do
    put_documents(project, [
      %{
        contexts: [%{mfa: {My.Repo, :paginate, 2}, argument: 1, scope: :options}],
        scopes: %{
          options: %{entries: [%{kind: :keyword, name: :after, value_scope: :cursors}]},
          cursors: %{entries: [%{kind: :literal, value: :start}]}
        }
      }
    ])

    assert labels(complete(project, "My.Repo.paginate(query, after: :st|)")) == [":start"]
  end

  test "matches a call on __MODULE__", %{project: project} do
    put_documents(project, [
      %{
        contexts: [%{mfa: {ScopeExample, :new, 2}, argument: 1, scope: :options}],
        scopes: %{options: %{entries: [%{kind: :keyword, name: :queue}]}}
      }
    ])

    source = """
    defmodule ScopeExample do
      def build(args), do: __MODULE__.new(args, qu|)
    end
    """

    assert labels(complete(project, source)) == ["queue"]
  end

  test "selects the scope of a sigil while another function does not parse", %{project: project} do
    put_documents(project, [
      %{
        contexts: [%{sigil: "H", scope: :markup}],
        scopes: %{markup: %{entries: [%{kind: :literal, value: :button}]}}
      }
    ])

    source = ~S[
      defmodule MyWeb.Page do
        def render(assigns) do
          ~H"""
          :bu|
          """
        end

        def other do
          x =
        end
      end
    ]

    assert labels(complete(project, source)) == [":button"]
  end

  describe "a sigil context" do
    setup %{project: project} do
      put_documents(project, [
        %{
          contexts: [
            %{sigil: "H", scope: :markup},
            %{sigil: "SQL", scope: :markup},
            %{sigil: "q", scope: :markup}
          ],
          scopes: %{markup: %{entries: [%{kind: :literal, value: :button}]}}
        }
      ])
    end

    test "applies in a sigil with a name of several letters", %{project: project} do
      assert labels(complete(project, ~S{x = ~SQL"select |"})) == [":button"]
      assert labels(complete(project, ~s{x = ~SQL"""\nselect |\n"""})) == [":button"]
    end

    test "applies after an escaped closing delimiter", %{project: project} do
      assert labels(complete(project, ~S{x = ~H"<a href=\"x\">hi</a>|"})) == [":button"]
    end

    test "applies after multi-byte characters", %{project: project} do
      assert labels(complete(project, ~S{x = ~H"<p>👍🏽</p>|"m})) == [":button"]
    end

    test "applies until the closing delimiter of a sigil that spans lines", %{project: project} do
      assert labels(complete(project, ~s{x = ~H"\n  <div>|\n  " <> foo()})) == [":button"]

      assert %Result{mode: :augment, candidates: []} =
               complete(project, ~s{x = ~H"\n  <div>\n  " <> f|oo()})
    end

    test "applies after a closing delimiter inside an interpolation", %{project: project} do
      assert labels(complete(project, ~S[x = ~q(a #{")"} b|) <> c])) == [":button"]

      assert %Result{mode: :augment, candidates: []} =
               complete(project, ~S[x = ~q(a #{")"} b) <> c|])
    end

    test "applies in a heredoc", %{project: project} do
      assert labels(complete(project, ~s{x =\n  ~H"""\n  <p>hi</p>|\n  """})) == [":button"]
    end
  end

  test "completes the entries of several documents", %{project: project} do
    put_documents(project, [
      query_document(),
      %{
        contexts: [%{mfa: {My.Query, :from, 2}, argument: 1, scope: :options}],
        scopes: %{
          options: %{
            entries: [
              %{kind: :keyword, name: :limit, doc: "Sets the maximum result count."},
              %{kind: :keyword, name: :where, value_scope: :macros},
              %{kind: :keyword, name: :preset, value_scope: :presets}
            ]
          },
          macros: %{entries: [%{kind: :literal, value: :published}]},
          presets: %{entries: [%{kind: :literal, value: :recent}]}
        }
      }
    ])

    assert labels(complete(project, "My.Query.from(User, |)")) == ["limit", "preset", "where"]
    assert labels(complete(project, "My.Query.from(User, limit: 1, |)")) == ["preset", "where"]

    assert labels(complete(project, "My.Query.from(User, where: |)")) ==
             [":published", "coalesce/2"]

    assert labels(complete(project, "My.Query.from(User, preset: |)")) == [":recent"]

    assert %Result{candidates: [%{documentation: "Sets the maximum result count."}]} =
             complete(project, "My.Query.from(User, lim|)")
  end

  test "completes the block of a call that also describes its last argument", %{
    project: project
  } do
    put_documents(project, [
      dsl_document(%{root: %{entries: [%{kind: :literal, value: :in_block}]}}),
      %{
        contexts: [%{mfa: {My.DSL, :configure, 1}, argument: 0, scope: :options}],
        scopes: %{options: %{entries: [%{kind: :keyword, name: :name}]}}
      }
    ])

    assert labels(complete(project, "My.DSL.configure do\n  |\nend")) == [":in_block"]
    assert labels(complete(project, "My.DSL.configure(|)")) == ["name"]
  end

  test "selects the scope of the innermost context", %{project: project} do
    put_documents(project, [
      query_document(),
      %{
        contexts: [%{sigil: "q", scope: :markup}],
        scopes: %{markup: %{entries: [%{kind: :literal, value: :button}]}}
      }
    ])

    assert labels(complete(project, "My.Query.from(User, |)")) == ["limit", "where"]
    assert labels(complete(project, ~S[My.Query.from(User, where: ~q(a |))])) == [":button"]

    assert labels(complete(project, ~S[x = ~q(👍🏽 #{My.Query.from(User, |)})])) ==
             ["limit", "where"]

    assert labels(complete(project, ~S[x = ~q(a #{b} |)])) == [":button"]
    assert labels(complete(project, ~S[x = ~q(a #{~q(b |)})])) == [":button"]
  end

  test "applies a language context to the code in and around calls", %{project: project} do
    put_documents(project, [
      query_document(),
      %{
        contexts: [
          %{language_id: "elixir", scope: :document},
          %{sigil: "q", scope: :markup}
        ],
        scopes: %{
          document: %{entries: [%{kind: :literal, value: :page}]},
          markup: %{entries: [%{kind: :literal, value: :button}]}
        }
      }
    ])

    assert labels(complete(project, "x = |")) == [":page"]
    assert labels(complete(project, "My.Query.from(User, |)")) == [":page", "limit", "where"]

    assert labels(complete(project, "My.Query.from(User, where: |)")) ==
             [":page", "coalesce/2"]

    assert labels(complete(project, ~S[My.Query.from(User, where: ~q(a |))])) == [":button"]
    assert labels(complete(project, ~S[x = ~q(a #{|})])) == [":page"]
  end

  defp labels(%Result{mode: :augment, candidates: candidates, incomplete?: true}) do
    candidates
    |> Enum.map(fn
      %{name: name, arity: arity} -> "#{name}/#{arity}"
      candidate -> candidate.label
    end)
    |> Enum.sort()
  end

  defp dsl_document(scopes) do
    %{contexts: [%{mfa: {My.DSL, :configure, 1}, block: :do, scope: :root}], scopes: scopes}
  end
end
