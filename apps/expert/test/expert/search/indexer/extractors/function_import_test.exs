defmodule Expert.Search.Indexer.Extractors.FunctionImportTest do
  use Expert.Test.ExtractorCase

  def index(source) do
    do_index(source, fn entry -> entry.type == {:function, :import} end)
  end

  describe "indexing import lists" do
    test "creates an import reference for each entry of an only list" do
      code = in_a_module("import Other, only: [run: 1, stop: 0]")

      {:ok, [run, stop], _} = index(code)

      assert run.subject == "Other.run/1"
      assert run.type == {:function, :import}
      assert run.subtype == :reference
      assert "run" = extract(code, run.range)

      assert stop.subject == "Other.stop/0"
      assert "stop" = extract(code, stop.range)
    end

    test "creates import references for an except list" do
      code = in_a_module("import Other, except: [run: 1]")

      {:ok, [run], _} = index(code)

      assert run.subject == "Other.run/1"
      assert "run" = extract(code, run.range)
    end

    test "creates import references for names ending in a question mark or a bang" do
      code = in_a_module("import Other, only: [valid?: 1, save!: 2]")

      {:ok, [valid, save], _} = index(code)

      assert valid.subject == "Other.valid?/1"
      assert "valid?" = extract(code, valid.range)
      assert save.subject == "Other.save!/2"
      assert "save!" = extract(code, save.range)
    end

    test "expands aliased modules" do
      code =
        ~q"""
        alias Grandparent.Parent.Child
        import Child, only: [run: 1]
        """
        |> in_a_module()

      {:ok, [run], _} = index(code)

      assert run.subject == "Grandparent.Parent.Child.run/1"
    end

    test "creates import references when other options are present" do
      code = in_a_module("import Other, warn: false, only: [run: 1]")

      {:ok, [run], _} = index(code)

      assert run.subject == "Other.run/1"
      assert "run" = extract(code, run.range)
    end

    test "creates import references for the same name with different arities" do
      code = in_a_module("import Other, only: [run: 1, run: 2]")

      {:ok, entries, _} = index(code)

      assert Enum.map(entries, & &1.subject) == ["Other.run/1", "Other.run/2"]
    end

    test "creates import references for a multi-line list" do
      code =
        ~q"""
        import Other,
          only: [
            run: 1,
            stop: 0
          ]
        """
        |> in_a_module()

      {:ok, [run, stop], _} = index(code)

      assert "run" = extract(code, run.range)
      assert "stop" = extract(code, stop.range)
    end

    test "does not create import references for atom options" do
      code = in_a_module("import Other, only: :functions")

      assert {:ok, [], _} = index(code)
    end

    test "does not create import references for an import without options" do
      code = in_a_module("import Other")

      assert {:ok, [], _} = index(code)
    end

    test "does not create import references for alias or require" do
      code =
        ~q"""
        alias Other, only: [run: 1]
        require Other
        """
        |> in_a_module()

      assert {:ok, [], _} = index(code)
    end
  end
end
