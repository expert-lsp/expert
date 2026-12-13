defmodule Engine.ExtensionHandlersTest do
  use ExUnit.Case, async: true

  alias Engine.ExtensionHandlers

  defmodule Fixture do
    def complete(request), do: [request]
  end

  test "gives handlers the names of imports as atoms" do
    request = %{imports: [{Enum, "map", 2}]}

    assert [%{imports: [{Enum, :map, 2}]}] =
             ExtensionHandlers.run({Fixture, :complete}, request)
  end
end
