defmodule Engine.Build.MixListenerTest do
  use ExUnit.Case
  use Patch

  import Forge.EngineApi.Messages

  alias Engine.Build.MixListener

  @moduletag :tmp_dir

  @old "defmodule MixListenerFixture do\n  def a, do: 1\nend"
  @new "defmodule MixListenerFixture do\n  def a, do: 1\n  def b, do: 2\nend"

  setup %{tmp_dir: tmp_dir} do
    test_pid = self()

    patch(Engine, :broadcast, fn message ->
      send(test_pid, message)
      :ok
    end)

    Code.prepend_path(tmp_dir)

    on_exit(fn ->
      Code.delete_path(tmp_dir)
      unload(MixListenerFixture)
      unload(:mix_listener_fixture)
    end)

    {:ok, listener: start_supervised!(MixListener)}
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
  end

  defp compile(source) do
    [{module, binary}] = Code.compile_string(source)
    unload(module)
    binary
  end

  defp beam_path(tmp_dir, module) do
    Path.join(tmp_dir, "#{module}.beam")
  end

  defp modules_compiled(listener, os_pid, diff) do
    diff = Map.merge(%{added: [], changed: [], removed: [], timestamp: 0}, diff)
    info = %{app: :fixture, scm: Mix.SCM.Path, os_pid: os_pid, modules_diff: diff}
    send(listener, {:modules_compiled, info})
    :sys.get_state(listener)
  end

  test "reloads a module another instance changed", %{listener: listener, tmp_dir: tmp_dir} do
    path = beam_path(tmp_dir, MixListenerFixture)
    new = compile(@new)
    old = compile(@old)
    {:module, MixListenerFixture} = :code.load_binary(MixListenerFixture, [], old)
    File.write!(path, new)

    modules_compiled(listener, "0", %{changed: [MixListenerFixture]})

    assert function_exported?(MixListenerFixture, :b, 0)
    assert_received module_updated(name: MixListenerFixture, functions: functions)
    assert {:b, 0} in functions
  end

  test "loads a module another instance added", %{listener: listener, tmp_dir: tmp_dir} do
    File.write!(beam_path(tmp_dir, MixListenerFixture), compile(@new))

    modules_compiled(listener, "0", %{added: [MixListenerFixture]})

    assert function_exported?(MixListenerFixture, :b, 0)
    assert_received module_updated(name: MixListenerFixture)
  end

  test "unloads a module another instance removed", %{listener: listener} do
    {:module, MixListenerFixture} = :code.load_binary(MixListenerFixture, [], compile(@old))

    modules_compiled(listener, "0", %{removed: [MixListenerFixture]})

    refute Code.loaded?(MixListenerFixture)
  end

  test "updates the modules of the compiled application", %{listener: listener} do
    properties = [description: ~c"fixture", vsn: ~c"0.1.0", modules: [MixListenerFixture, Kept]]
    :ok = :application.load({:application, :fixture, properties})
    on_exit(fn -> :application.unload(:fixture) end)

    modules_compiled(listener, "0", %{added: [Added], removed: [MixListenerFixture]})

    assert Application.spec(:fixture, :modules) == [Kept, Added]
  end

  test "keeps the modules this instance compiled", %{listener: listener, tmp_dir: tmp_dir} do
    new = compile(@new)
    {:module, MixListenerFixture} = :code.load_binary(MixListenerFixture, [], compile(@old))
    File.write!(beam_path(tmp_dir, MixListenerFixture), new)

    modules_compiled(listener, System.pid(), %{changed: [MixListenerFixture]})

    refute function_exported?(MixListenerFixture, :b, 0)
    refute_received module_updated()
  end

  test "loads an erlang module without broadcasting it", %{listener: listener, tmp_dir: tmp_dir} do
    forms = [
      {:attribute, 1, :module, :mix_listener_fixture},
      {:attribute, 1, :export, [a: 0]},
      {:function, 1, :a, 0, [{:clause, 1, [], [], [{:atom, 1, :ok}]}]}
    ]

    {:ok, :mix_listener_fixture, binary} = :compile.forms(forms)
    File.write!(beam_path(tmp_dir, :mix_listener_fixture), binary)

    modules_compiled(listener, "0", %{added: [:mix_listener_fixture]})

    assert function_exported?(:mix_listener_fixture, :a, 0)
    refute_received module_updated()
  end
end
