defmodule Engine.ExtensionHandlersTest do
  use ExUnit.Case, async: true

  alias Engine.ExtensionHandlers

  defmodule Fixture do
    def complete(request), do: [request]
  end

  test "gives handlers the names of a request as atoms" do
    target = {"Elixir.Enum", "map", 2}

    request = %{
      imports: [{Enum, "map", 2}],
      call: %{target: target},
      semantic: %{scope: {:atom, "options"}, target: target}
    }

    assert [request] =
             ExtensionHandlers.run({"#{Fixture}", "complete"}, request)

    assert request == %{
             imports: [{Enum, :map, 2}],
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
