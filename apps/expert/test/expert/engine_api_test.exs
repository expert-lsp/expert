defmodule Expert.EngineApiTest do
  use ExUnit.Case, async: false
  use Patch

  import Forge.Test.Fixtures

  alias Expert.EngineApi
  alias Forge.Project

  defmodule Fixture do
    def wait(test_pid) do
      send(test_pid, {:handler_started, self()})
      Process.sleep(:infinity)
    end
  end

  describe "call_handler/3" do
    setup do
      patch(Project, :node_name, fn _project -> Node.self() end)
      start_supervised!({Task.Supervisor, name: Engine.ExtensionHandlers.Supervisor})
      :ok
    end

    test "stops a handler when its caller stops" do
      test_pid = self()

      caller =
        spawn(fn -> EngineApi.call_handler(project(), {"#{Fixture}", "wait"}, test_pid) end)

      assert_receive {:handler_started, handler}
      ref = Process.monitor(handler)
      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    end
  end
end
