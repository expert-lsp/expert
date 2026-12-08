defmodule Forge.Namespace.Transform.BeamsTest do
  use ExUnit.Case, async: false
  use Patch

  alias Forge.Namespace.Transform.Beams

  @moduletag tmp_dir: true

  describe "apply/1 with an erlang module of a namespaced app" do
    setup do
      patch(Mix.Tasks.Namespace, :app_names, [:fake])
      patch(Mix.Tasks.Namespace, :erlang_modules, MapSet.new([:fake_tokenizer]))
      :ok
    end

    test "prefixes the module", %{tmp_dir: tmp_dir} do
      beam_path =
        compile_erlang(tmp_dir, """
        -module(fake_tokenizer).
        -export([file/0]).
        file() -> fake_tokenizer:module_info(module).
        """)

      Beams.apply(beam_path)

      assert {:module, module} = load(tmp_dir, :xp_fake_tokenizer)
      assert module.file() == :xp_fake_tokenizer
      refute File.exists?(beam_path)
    end

    test "prefixes a record named after the module", %{tmp_dir: tmp_dir} do
      beam_path =
        compile_erlang(tmp_dir, """
        -module(fake_tokenizer).
        -export([new/1, file/1, rename/2, index/0]).
        -record(fake_tokenizer, {file}).
        new(File) -> #fake_tokenizer{file = File}.
        file(Scope) -> Scope#fake_tokenizer.file.
        rename(Scope, File) -> Scope#fake_tokenizer{file = File}.
        index() -> #fake_tokenizer.file.
        """)

      Beams.apply(beam_path)

      assert {:module, module} = load(tmp_dir, :xp_fake_tokenizer)

      scope = module.new("a.ex")
      assert scope == {:xp_fake_tokenizer, "a.ex"}
      assert module.file(scope) == "a.ex"
      assert module.rename(scope, "b.ex") == {:xp_fake_tokenizer, "b.ex"}
      assert module.index() == 2
    end
  end

  describe "apply_to_all/2 crash handling" do
    test "raises when worker process crashes", %{tmp_dir: tmp_dir} do
      # We need total_files to be > 0 in block_until_done to enter the
      # receive loop
      File.mkdir_p!(Path.join([tmp_dir, "lib", "fake"]))
      File.write!(Path.join([tmp_dir, "lib", "fake", "Elixir.Fake.beam"]), "")

      patch(Mix.Tasks.Namespace, :app_names, [:fake])

      # Force a crash inside the worker. :beam_lib.chunks is the first
      # remote call in apply/1, so patching it sidesteps the with clause that
      # would otherwise handle a graceful error return.
      patch(:beam_lib, :chunks, fn _path, _chunks ->
        raise "simulated beam_lib crash"
      end)

      assert_raise RuntimeError, ~r/Beam rewriting worker crashed/, fn ->
        Beams.apply_to_all(tmp_dir, no_progress: true)
      end
    end
  end

  defp compile_erlang(tmp_dir, source) do
    source_path = Path.join(tmp_dir, "fake_tokenizer.erl")
    File.write!(source_path, source)

    {:ok, :fake_tokenizer} =
      :compile.file(String.to_charlist(source_path), [
        :debug_info,
        outdir: String.to_charlist(tmp_dir)
      ])

    Path.join(tmp_dir, "fake_tokenizer.beam")
  end

  defp load(tmp_dir, module) do
    :code.purge(module)
    :code.load_abs(String.to_charlist(Path.join(tmp_dir, Atom.to_string(module))))
  end
end
