defmodule Engine.ExtensionHandlersTest do
  use ExUnit.Case, async: true

  alias Engine.ExtensionHandlers

  defmodule Fixture do
    def complete(request), do: [request]
  end

  test "delivers the calls, sigils and compiler environments of files as plain Elixir data" do
    env = %{
      module: "Elixir.Page",
      function: {"home", 1},
      aliases: %{["Q"] => "Elixir.Query"},
      imports: [{"Elixir.Enum", "map", 2}]
    }

    request = %{
      files: [
        %{path: "a.ex", calls: [%{target: {"Elixir.Router", "get", 3}}]},
        %{path: "b.ex", sigils: [%{environment: Map.delete(env, :function)}], environments: []},
        %{path: "c.heex", sigils: [], environments: [env]}
      ]
    }

    assert [
             %{
               files: [
                 %{path: "a.ex", calls: [%{target: {Router, :get, 3}}]},
                 %{path: "b.ex", sigils: [%{environment: at_sigil}], environments: []},
                 %{path: "c.heex", sigils: [], environments: [environment]}
               ]
             }
           ] =
             ExtensionHandlers.run({"#{Fixture}", "complete"}, request)

    assert environment == %{
             module: Page,
             function: {:home, 1},
             aliases: %{[:Q] => Query},
             imports: [{Enum, :map, 2}]
           }

    assert at_sigil == Map.delete(environment, :function)
  end

  test "gives handlers the names of a request as atoms" do
    target = {"Elixir.Enum", "map", 2}

    request = %{
      aliases: %{["Lists"] => "Elixir.List", [:Maps] => Map},
      imports: [{Enum, "map", 2}, {"Elixir.List", "first", 1}],
      call: %{target: target},
      semantic: %{scope: {:atom, "options"}, target: target}
    }

    assert [request] =
             ExtensionHandlers.run({"#{Fixture}", "complete"}, request)

    assert request == %{
             aliases: %{[:Lists] => List, [:Maps] => Map},
             imports: [{Enum, :map, 2}, {List, :first, 1}],
             call: %{target: {Enum, :map, 2}},
             semantic: %{scope: :options, target: {Enum, :map, 2}}
           }
  end

  test "gives handlers the targets of calls as atoms" do
    request = %{files: [%{path: "router.ex", calls: [%{target: {"Elixir.Enum", "map", 2}}]}]}

    assert [%{files: [%{calls: [%{target: {Enum, :map, 2}}]}]}] =
             ExtensionHandlers.run({"#{Fixture}", "complete"}, request)
  end
end
