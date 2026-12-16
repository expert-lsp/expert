defmodule Engine.ExtensionHandlersTest do
  use ExUnit.Case, async: true

  alias Engine.ExtensionHandlers

  defmodule Fixture do
    def complete(request), do: [request]
    def raise_error(_request), do: raise("handler failed")
    def sleep(_request), do: Process.sleep(:infinity)

    def wait(test_pid) do
      send(test_pid, {:handler_started, self()})

      receive do
        :continue -> :done
      end
    end
  end

  setup do
    start_supervised!({Task.Supervisor, name: ExtensionHandlers.Supervisor})
    :ok
  end

  test "returns the exception of a handler that raises" do
    assert [{:error, message}] =
             ExtensionHandlers.call_all([{"#{Fixture}", "raise_error"}], :request)

    assert message =~ "handler failed"
  end

  test "stops a handler that runs past the timeout" do
    assert [{:error, "timed out after 50 ms"}, {:ok, [:request]}] =
             ExtensionHandlers.call_all(
               [{"#{Fixture}", "sleep"}, {"#{Fixture}", "complete"}],
               :request,
               50
             )
  end

  test "gives handlers the names of a request as atoms" do
    target = {"Elixir.Enum", "map", 2}

    request = %{
      imports: [{Enum, "map", 2}],
      call: %{target: target},
      semantic: %{scope: {:atom, "options"}, target: target}
    }

    assert [{:ok, [request]}] =
             ExtensionHandlers.call_all([{"#{Fixture}", "complete"}], request)

    assert request == %{
             imports: [{Enum, :map, 2}],
             call: %{target: {Enum, :map, 2}},
             semantic: %{scope: :options, target: {Enum, :map, 2}}
           }
  end

  test "gives handlers the targets of calls as atoms" do
    request = %{files: [%{path: "router.ex", calls: [%{target: {"Elixir.Enum", "map", 2}}]}]}

    assert [{:ok, [%{files: [%{calls: [%{target: {Enum, :map, 2}}]}]}]}] =
             ExtensionHandlers.call_all([{"#{Fixture}", "complete"}], request)
  end

  test "runs one handler at a time" do
    test_pid = self()

    task =
      Task.async(fn ->
        ExtensionHandlers.call_all([{"#{Fixture}", "wait"}, {"#{Fixture}", "wait"}], test_pid)
      end)

    assert_receive {:handler_started, first_pid}
    refute_receive {:handler_started, _handler_pid}, 50
    send(first_pid, :continue)

    assert_receive {:handler_started, second_pid}
    send(second_pid, :continue)

    assert Task.await(task) == [{:ok, :done}, {:ok, :done}]
  end
end
