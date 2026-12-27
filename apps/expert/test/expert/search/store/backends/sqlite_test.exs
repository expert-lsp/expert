defmodule Expert.Search.Store.Backends.SqliteTest do
  use ExUnit.Case, async: false
  use Patch

  alias Expert.Search.Store.Backends.Sqlite
  alias Forge.Document
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Project
  alias Forge.Search.Indexer.Entry

  setup do
    {:ok, _} = Application.ensure_all_started(:briefly)
    # Test-name directories can exceed Windows' path limit once SQLite appends its journal suffix.
    {:ok, root} = Briefly.create(directory: true)
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    # Delete the directory after the supervised SQLite connection has closed.
    :ok = Briefly.give_away(root, supervisor)
    project = root |> Document.Path.to_uri() |> Project.new()
    runtime_versions = %{erlang: "engine-erlang", elixir: "engine-elixir"}

    {:ok, project: project, runtime_versions: runtime_versions}
  end

  defp range(line, from, to) do
    blank_lines = String.duplicate(String.duplicate(" ", 80) <> "\n", 20)
    document = Document.new("file:///fixture.ex", blank_lines, 1)
    Range.new(Position.new(document, line, from), Position.new(document, line, to))
  end

  defp stored(%Entry{subtype: :reference} = entry) do
    %Entry{
      entry
      | id: nil,
        block_id: :root,
        application: nil,
        subject: stored_subject(entry.subject),
        range: kept(entry.range)
    }
  end

  defp stored(%Entry{} = entry), do: entry

  defp stored_subject(subject) when is_atom(subject), do: inspect(subject)
  defp stored_subject(subject), do: subject

  defp kept(%Range{start: start_position, end: end_position}) do
    %Range{start: kept(start_position), end: kept(end_position)}
  end

  defp kept(%Position{line: line, character: character}) do
    %Position{line: line, character: character, utf16_character: character - 1}
  end

  describe "prepare/1" do
    test "creates an index for wildcard subject searches constrained by type and subtype", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      database_path = Sqlite.database_path(project, runtime_versions)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      {:ok, conn} = Exqlite.Basic.open(database_path)

      result =
        Exqlite.Basic.exec(
          conn,
          """
          EXPLAIN QUERY PLAN
          SELECT def_blobs.entry
          FROM defs
          JOIN def_blobs ON def_blobs.entry_key = defs.entry_key
          WHERE type_id = (SELECT id FROM types WHERE type = ?)
          """,
          [{:blob, :erlang.term_to_binary(:module)}]
        )

      assert {:ok, rows, _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      assert Enum.any?(rows, fn row ->
               plan = row |> List.last() |> to_string()

               String.contains?(plan, "defs_type_idx") and
                 String.contains?(plan, "type_id=?")
             end)
    end

    test "stores only entry data that is not available in the defs table", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      database_path = Sqlite.database_path(project, runtime_versions)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      {:ok, conn} = Exqlite.Basic.open(database_path)

      result = Exqlite.Basic.exec(conn, "PRAGMA table_info(defs)")
      assert {:ok, entry_columns, _columns} = Exqlite.Basic.rows(result)

      result = Exqlite.Basic.exec(conn, "PRAGMA table_info(def_blobs)")
      assert {:ok, blob_columns, _columns} = Exqlite.Basic.rows(result)

      assert :ok = Exqlite.Basic.close(conn)

      refute Enum.any?(entry_columns, fn [_cid, name | _] -> name == "entry" end)

      assert Enum.any?(entry_columns, fn [_cid, name, type | _] ->
               name == "entry_key" and type == "INTEGER"
             end)

      assert Enum.any?(entry_columns, fn [_cid, name, type | _] ->
               name == "id" and type == "INTEGER"
             end)

      assert Enum.any?(blob_columns, fn [_cid, name | _] -> name == "entry" end)

      assert Enum.any?(blob_columns, fn [_cid, name, type | _] ->
               name == "entry_key" and type == "INTEGER"
             end)
    end

    @tag :tmp_dir
    test "stores entry caller", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "orders.ex")
      document = Document.new(Document.Path.to_uri(path), "Payments.charge(1)\n", 1)

      entry = %Entry{
        id: 1,
        block_id: :root,
        path: path,
        range: Range.new(Position.new(document, 1, 1), Position.new(document, 1, 19)),
        subject: "Payments.charge/1",
        caller: "Orders.checkout/1",
        type: {:function, :usage},
        subtype: :reference
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [entry])

      stored = stored(entry)

      assert [^stored] =
               Sqlite.find_by_subject(
                 project,
                 "Payments.charge/1",
                 {:function, :usage},
                 :reference
               )
    end

    test "stores lean entry blobs and reconstructs entries from both tables", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      database_path = Sqlite.database_path(project, runtime_versions)

      block_range = %Range{
        start: %Position{line: 1, character: 1},
        end: %Position{line: 2, character: 1}
      }

      range = %Range{
        start: %Position{line: 3, character: 1},
        end: %Position{line: 4, character: 1}
      }

      entry = %Entry{
        application: :sample,
        id: 1,
        block_id: :root,
        block_range: block_range,
        path: "/a/path/that/must/not/be/duplicated.ex",
        range: range,
        subject: "Lean.Module.function/0",
        subtype: :definition,
        type: :module,
        metadata: %{detail: :kept}
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [entry])

      {:ok, conn} = Exqlite.Basic.open(database_path)
      result = Exqlite.Basic.exec(conn, "SELECT entry FROM def_blobs")
      assert {:ok, [[entry_blob]], _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      # the positions' shared context line is stored once, and referenced by index
      assert {
               nil,
               :sample,
               {nil},
               {{1, 1, false, 0, 0, 1}, {2, 1, false, 0, 0, 1}},
               {{3, 1, false, 0, 0, 1}, {4, 1, false, 0, 0, 1}},
               %{detail: :kept}
             } = :erlang.binary_to_term(entry_blob)

      assert [^entry] = Sqlite.find_by_subject(project, "Lean.Module.function/0", :_, :_)
    end

    test "recreates a database with a different schema version", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      database_path = Sqlite.database_path(project, runtime_versions)

      File.mkdir_p!(Path.dirname(database_path))
      {:ok, conn} = Exqlite.Basic.open(database_path)

      result =
        Exqlite.Basic.exec(conn, """
        CREATE TABLE schema (
          id INTEGER PRIMARY KEY,
          version INTEGER NOT NULL,
          inserted_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        )
        """)

      assert {:ok, [], []} = Exqlite.Basic.rows(result)

      result = Exqlite.Basic.exec(conn, "INSERT INTO schema (version) VALUES (?)", [999])
      assert {:ok, [], []} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert Path.basename(database_path) == "source.index.sqlite3"

      {:ok, conn} = Exqlite.Basic.open(database_path)
      result = Exqlite.Basic.exec(conn, "SELECT version FROM schema")
      assert {:ok, [[14]], ["version"]} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)
    end
  end

  describe "replace_all/2" do
    test "persists entries", %{project: project, runtime_versions: runtime_versions} do
      entry = %Entry{
        id: 1,
        subject: Persisted.Module,
        path: "/persisted.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [entry])
      assert :ok = stop_supervised!(:sqlite)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :stale} = Sqlite.prepare(pid)
      assert [^entry] = Sqlite.find_by_subject(project, Persisted.Module, :_, :_)
    end

    test "persists batches from encode_batch/1 the same as plain entries", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      entries =
        for id <- 1..5 do
          %Entry{
            id: id,
            subject: "Encoded.function_#{id}/0",
            path: "/encoded.ex",
            type: {:function, :public},
            subtype: :definition,
            block_id: :root
          }
        end

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      replacement = fn write_batch ->
        with :ok <- write_batch.([Sqlite.encode_batch(entries)]) do
          {:ok, :replaced}
        end
      end

      assert {:ok, :replaced} = Sqlite.replace_all(project, replacement)

      assert Enum.sort_by(
               Sqlite.find_by_subject(project, :_, {:function, :public}, :definition),
               & &1.id
             ) ==
               entries
    end

    @tag :tmp_dir
    test "keeps the characters of an occurrence as the client counts them", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      document = Document.new("file:///emoji.ex", "  😀 = Foo.bar()\n", 1)

      reference = %Entry{
        id: 1,
        path: Path.join(tmp_dir, "emoji.ex"),
        subject: "Foo.bar/0",
        type: {:function, :usage},
        subtype: :reference,
        block_id: :root,
        range: Range.new(Position.new(document, 1, 7), Position.new(document, 1, 16))
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [reference])

      assert [%Entry{range: range}] = Sqlite.find_by_subject(project, "Foo.bar/0", :_, :_)
      assert %Position{character: 7, utf16_character: 7} = range.start
      assert %Position{character: 16, utf16_character: 16} = range.end
    end

    @tag :tmp_dir
    test "finds references by subject, prefix, subjects and caller", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "references.ex")

      reference = fn fields ->
        struct!(
          %Entry{path: path, subtype: :reference, block_id: 5, application: :app},
          fields
        )
      end

      call =
        reference.(
          id: 10,
          range: range(3, 5, 29),
          subject: "Referenced.Target.run/1",
          type: {:function, :usage},
          caller: "Referenced.Caller.go/0"
        )

      call_module =
        reference.(
          id: 11,
          range: range(3, 5, 22),
          subject: Referenced.Target,
          type: :module
        )

      plain_module =
        reference.(
          id: 12,
          block_id: :root,
          range: range(4, 5, 22),
          subject: Referenced.Target,
          type: :module
        )

      nested_call =
        reference.(
          id: 13,
          range: range(5, 5, 34),
          subject: "Referenced.Target.Inner.run/0",
          type: {:function, :usage},
          caller: "Referenced.Caller.go/0"
        )

      nested_module =
        reference.(
          id: 14,
          range: range(5, 5, 28),
          subject: Referenced.Target.Inner,
          type: :module
        )

      entries = [call, call_module, plain_module, nested_call, nested_module]

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, entries)

      {:ok, conn} = Exqlite.Basic.open(Sqlite.database_path(project, runtime_versions))
      result = Exqlite.Basic.exec(conn, "SELECT count(*) FROM refs")
      assert {:ok, [[3]], _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      key = fn entry -> {stored_subject(entry.subject), entry.range.start.line} end
      keys = fn found -> found |> Enum.map(key) |> Enum.sort() end

      assert Enum.sort_by(Sqlite.find_by_paths(project, [path], :_, :_), key) ==
               entries |> Enum.map(&stored/1) |> Enum.sort_by(key)

      assert keys.(Sqlite.find_by_subject(project, Referenced.Target, :module, :reference)) == [
               {"Referenced.Target", 3},
               {"Referenced.Target", 4}
             ]

      assert keys.(Sqlite.find_by_subject(project, Referenced.Target, :_, :_)) == [
               {"Referenced.Target", 3},
               {"Referenced.Target", 4}
             ]

      assert keys.(Sqlite.find_by_subject(project, "Referenced.Target.run/1", :_, :_)) == [
               {"Referenced.Target.run/1", 3}
             ]

      assert keys.(Sqlite.find_by_subject(project, :_, :module, :reference)) ==
               Enum.sort([
                 {"Referenced.Target", 3},
                 {"Referenced.Target", 4},
                 {"Referenced.Target.Inner", 5}
               ])

      assert keys.(Sqlite.find_by_prefix(project, "Referenced.Target", :module, :reference)) ==
               Enum.sort([
                 {"Referenced.Target", 3},
                 {"Referenced.Target", 4},
                 {"Referenced.Target.Inner", 5}
               ])

      assert keys.(Sqlite.find_by_prefix(project, "Referenced.Target", :_, :_)) ==
               keys.(entries)

      assert keys.(
               Sqlite.find_by_subjects(
                 project,
                 [Referenced.Target, Referenced.Target.Inner],
                 :module,
                 :_
               )
             ) ==
               Enum.sort([
                 {"Referenced.Target", 3},
                 {"Referenced.Target", 4},
                 {"Referenced.Target.Inner", 5}
               ])

      assert keys.(Sqlite.find_by_caller(project, "Referenced.Caller.go/0", path, :_, :_)) ==
               Enum.sort([{"Referenced.Target.run/1", 3}, {"Referenced.Target.Inner.run/0", 5}])

      assert Sqlite.path_to_ids(project) == %{path => 14}
    end

    test "restores entries and indexes when replacement fails", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      old_entry = %Entry{
        id: 1,
        subject: Persisted.Module,
        path: "/persisted.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      invalid_entry = %Entry{
        id: 2,
        subject: Invalid.Module,
        path: nil,
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [old_entry])
      spy(Exqlite.Basic)

      replacement = fn write_batch ->
        with :ok <-
               write_batch.([
                 Sqlite.encode_batch([%Entry{old_entry | id: 3, subject: New.Module}])
               ]),
             :ok <- write_batch.([Sqlite.encode_batch([invalid_entry])]) do
          {:ok, :replaced}
        end
      end

      assert {:error, _reason} = Sqlite.replace_all(project, replacement)

      assert_called(
        Exqlite.Basic.exec(_, "DROP INDEX IF EXISTS defs_caller_idx", []),
        1
      )

      assert [^old_entry] = Sqlite.find_by_subject(project, Persisted.Module, :_, :_)
      assert [] = Sqlite.find_by_subject(project, New.Module, :_, :_)

      database_path = Sqlite.database_path(project, runtime_versions)
      {:ok, conn} = Exqlite.Basic.open(database_path)
      result = Exqlite.Basic.exec(conn, "SELECT name FROM sqlite_master WHERE type = 'index'")
      assert {:ok, rows, _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      index_names = MapSet.new(rows, fn [name] -> name end)

      assert MapSet.subset?(
               MapSet.new([
                 "defs_definitions_idx",
                 "defs_caller_idx",
                 "defs_id_idx",
                 "defs_file_block_idx",
                 "defs_type_idx",
                 "refs_subject_idx",
                 "refs_file_idx"
               ]),
               index_names
             )
    end
  end

  describe "replace_all/2 with references" do
    setup %{project: project, runtime_versions: runtime_versions} do
      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      :ok
    end

    @tag :tmp_dir
    test "reads callers back from the definitions written with them", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "callers.ex")

      definition = fn id, subject, type ->
        %Entry{
          id: id,
          path: path,
          subject: subject,
          type: type,
          subtype: :definition,
          block_id: :root
        }
      end

      call = fn id, line, caller ->
        %Entry{
          id: id,
          path: path,
          range: range(line, 1, 13),
          subject: "Callee.run/0",
          type: {:function, :usage},
          subtype: :reference,
          block_id: :root,
          caller: caller
        }
      end

      calls = [
        call.(10, 1, "Callers"),
        call.(11, 2, "Callers.go/1"),
        call.(12, 3, "Callers.defaults/1"),
        call.(13, 4, "Callers.defaults/2"),
        call.(14, 5, path),
        call.(15, 6, "Callers.undefined/0"),
        call.(16, 7, nil)
      ]

      entries =
        [
          definition.(1, Callers, :module),
          definition.(2, "Callers.go/1", {:function, :public}),
          # a function with a default argument: one id, one definition per arity
          definition.(3, "Callers.defaults/1", {:function, :public}),
          definition.(3, "Callers.defaults/2", {:function, :public})
        ] ++ calls

      assert :ok = Sqlite.replace_all(project, entries)

      callers =
        project
        |> Sqlite.find_by_subject("Callee.run/0", :_, :reference)
        |> Map.new(&{&1.range.start.line, &1.caller})

      assert callers == Map.new(calls, &{&1.range.start.line, &1.caller})

      for caller <- [
            "Callers",
            "Callers.go/1",
            "Callers.defaults/2",
            path,
            "Callers.undefined/0"
          ] do
        assert [%Entry{caller: ^caller}] = Sqlite.find_by_caller(project, caller, path, :_, :_)
      end
    end

    @tag :tmp_dir
    test "finds definitions and references by any prefix, across their module and name", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      subjects = [
        "Foo.Bar.baz/1",
        "Foo.Barn.qux/0",
        "Foo.bar/2",
        "foo/1",
        "Kernel.../2",
        "Foo.Bar"
      ]

      path = Path.join(tmp_dir, "prefixes.ex")

      entries =
        for {subject, id} <- Enum.with_index(subjects, 1),
            subtype <- [:definition, :reference] do
          %Entry{
            id: id,
            path: path,
            range: range(id, 1, 7),
            subject: subject,
            type:
              case {subtype, String.contains?(subject, "/")} do
                {:definition, false} -> :module
                {:definition, true} -> {:function, :public}
                {:reference, _} -> {:function, :usage}
              end,
            subtype: subtype,
            block_id: :root
          }
        end

      assert :ok = Sqlite.replace_all(project, entries)

      for prefix <- [
            "",
            "F",
            "Foo",
            "Foo.",
            "Foo.B",
            "Foo.Bar",
            "Foo.Bar.",
            "Foo.Bar.b",
            "Foo.b",
            "foo",
            "Kernel..",
            "Kernel...",
            "x"
          ],
          subtype <- [:definition, :reference, :_] do
        found =
          project
          |> Sqlite.find_by_prefix(prefix, :_, subtype)
          |> Enum.map(& &1.subject)
          |> Enum.sort()

        expected = Enum.filter(subjects, &String.starts_with?(&1, prefix))
        expected = if subtype == :_, do: expected ++ expected, else: expected

        assert found == Enum.sort(expected), inspect({prefix, subtype})
      end
    end
  end

  describe "replace_all/2 with indexed source entries" do
    test "handles modules defined with keyword do syntax", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      start_supervised!(Engine.ApplicationCache)
      {:ok, entries} = Expert.Search.Indexer.Source.index("/foo.ex", "defmodule Foo, do: :ok")

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      replacement = fn write_batch ->
        with :ok <- write_batch.([Sqlite.encode_batch(entries)]) do
          {:ok, :replaced}
        end
      end

      assert {:ok, :replaced} = Sqlite.replace_all(project, replacement)
    end
  end

  describe "encode_batch/1" do
    test "groups a file's rows by table and reports their count and max id" do
      definition = %Entry{
        id: 1,
        subject: "Batch.run/0",
        path: "/batch.ex",
        type: {:function, :public},
        subtype: :definition,
        block_id: :root
      }

      references =
        for id <- [2, 3] do
          %Entry{
            id: id,
            subject: "Batch.Target.go/0",
            path: "/batch.ex",
            type: {:function, :usage},
            subtype: :reference,
            caller: "Batch.run/0",
            block_id: :root,
            range: %Range{
              start: %Position{line: id, character: 1},
              end: %Position{line: id, character: 10}
            }
          }
        end

      structure = Entry.block_structure("/batch.ex", %{root: %{}})

      batch = Sqlite.encode_batch([definition | references] ++ [structure])

      assert [{^definition, _row}] = batch.definitions

      assert [["/batch.ex", "Batch.Target.", "go/0", _type, 3, "Batch.run/0", _occurrences]] =
               batch.refs

      assert [^structure] = batch.structures
      assert batch.rows == 3
      assert batch.max_ids == %{"/batch.ex" => 3}
    end
  end

  describe "insert/2" do
    test "persists entries", %{project: project, runtime_versions: runtime_versions} do
      entry = %Entry{
        id: 1,
        subject: Incremental.Module,
        path: "/incremental.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.insert(project, [entry])
      assert :ok = stop_supervised!(:sqlite)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :stale} = Sqlite.prepare(pid)
      assert [^entry] = Sqlite.find_by_subject(project, Incremental.Module, :_, :_)
    end
  end

  describe "apply_index_update/3" do
    test "replaces entries by path", %{project: project, runtime_versions: runtime_versions} do
      old_entry = %Entry{
        id: 1,
        subject: Replaced.Old,
        path: "/same.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      new_entry = %Entry{
        id: 2,
        subject: Replaced.New,
        path: "/same.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      assert {:ok, []} = Sqlite.apply_index_update(project, [old_entry], [])
      assert {:ok, [1]} = Sqlite.apply_index_update(project, [new_entry], [])

      assert [] = Sqlite.find_by_subject(project, Replaced.Old, :_, :_)
      assert [^new_entry] = Sqlite.find_by_subject(project, Replaced.New, :_, :_)

      database_path = Sqlite.database_path(project, runtime_versions)
      {:ok, conn} = Exqlite.Basic.open(database_path)

      result =
        Exqlite.Basic.exec(conn, """
        SELECT (SELECT COUNT(*) FROM defs), (SELECT COUNT(*) FROM def_blobs)
        """)

      assert {:ok, [[1, 1]], _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)
    end

    @tag :tmp_dir
    test "replaces a path that has reference rows", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "same.ex")

      definition = %Entry{
        id: 1,
        subject: Replaced.Old,
        path: path,
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      reference = %Entry{
        id: 2,
        subject: Replaced.Other,
        path: path,
        type: :module,
        subtype: :reference,
        block_id: :root,
        range: range(1, 1, 5)
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      assert {:ok, []} = Sqlite.apply_index_update(project, [definition, reference], [])
      assert {:ok, [1]} = Sqlite.apply_index_update(project, [], [path])

      assert [] = Sqlite.find_by_subject(project, Replaced.Other, :_, :_)
    end

    @tag :tmp_dir
    test "replaces entries via streamed batch update", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      old_entry = %Entry{
        id: 1,
        subject: Replaced.Old,
        path: "/same.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      new_entry = %Entry{
        id: 2,
        subject: Replaced.New,
        path: "/same.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert {:ok, []} = Sqlite.apply_index_update(project, [old_entry], [])

      update = fn write_batch ->
        with :ok <- write_batch.([Sqlite.encode_batch([new_entry])]) do
          {:ok, :updated}
        end
      end

      assert {:ok, [1], :updated} = Sqlite.apply_index_update(project, update, ["/same.ex"])
      assert [] = Sqlite.find_by_subject(project, Replaced.Old, :_, :_)
      assert [^new_entry] = Sqlite.find_by_subject(project, Replaced.New, :_, :_)
    end

    test "clears more files than SQLite binds at once", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      paths = for index <- 1..40_000, do: "/many/file_#{index}.ex"

      entries =
        for {path, id} <- Enum.with_index(paths, 1) do
          %Entry{
            id: id,
            subject: "Many.function_#{id}/0",
            path: path,
            type: {:function, :public},
            subtype: :definition,
            block_id: :root
          }
        end

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, entries)

      update = fn write_batch ->
        with :ok <- write_batch.([]), do: {:ok, :updated}
      end

      assert {:ok, deleted_ids, :updated} = Sqlite.apply_index_update(project, update, paths)
      assert Enum.sort(deleted_ids) == Enum.to_list(1..40_000)
      assert Sqlite.path_to_ids(project) == %{}
    end

    test "chunks blob deletes that exceed SQLite's variable limit", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      path = "/large_generated.ex"

      old_entries =
        Enum.map(1..32_767, fn id ->
          %Entry{
            id: id,
            subject: "Old",
            path: path,
            type: :module,
            subtype: :definition,
            block_id: :root
          }
        end)

      new_entry = %Entry{
        id: 32_768,
        subject: "New",
        path: path,
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, old_entries)
      assert {:ok, deleted_ids} = Sqlite.apply_index_update(project, [new_entry], [])
      assert length(deleted_ids) == 32_767
      assert [] = Sqlite.find_by_subject(project, "Old", :_, :_)
      assert [^new_entry] = Sqlite.find_by_subject(project, "New", :_, :_)

      database_path = Sqlite.database_path(project, runtime_versions)
      {:ok, conn} = Exqlite.Basic.open(database_path)

      result =
        Exqlite.Basic.exec(conn, """
        SELECT (SELECT COUNT(*) FROM defs), (SELECT COUNT(*) FROM def_blobs)
        """)

      assert {:ok, [[1, 1]], _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)
    end
  end

  describe "parent/2" do
    test "returns the containing entry", %{project: project, runtime_versions: runtime_versions} do
      path = "/blocks.ex"

      parent = %Entry{
        id: 1,
        subject: Parent,
        path: path,
        type: :module,
        subtype: :definition,
        block_id: 1
      }

      child = %Entry{
        id: 2,
        subject: Parent.Child,
        path: path,
        type: :module,
        subtype: :definition,
        block_id: 2
      }

      structure = Entry.block_structure(path, %{1 => %{2 => %{}}})

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [parent, child, structure])

      assert {:ok, ^parent} = Sqlite.parent(project, child)
    end
  end

  describe "structure_for_path/2" do
    test "returns the block structure", %{project: project, runtime_versions: runtime_versions} do
      path = "/blocks.ex"
      structure = Entry.block_structure(path, %{1 => %{2 => %{}}})

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [structure])

      assert {:ok, %{1 => %{2 => %{}}}} = Sqlite.structure_for_path(project, path)
    end
  end

  describe "modules" do
    setup %{project: project, runtime_versions: runtime_versions} do
      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      :ok
    end

    test "replaces every stored module", %{project: project} do
      old = {"/ebin/Elixir.Old.beam", "Elixir.Old", :app, %{functions: [{"run", 0}], macros: []}}
      new = {"/ebin/Elixir.New.beam", "Elixir.New", :app, %{functions: [], macros: [{"run", 1}]}}

      assert :ok = Sqlite.replace_modules(project, [old])
      assert :ok = Sqlite.replace_modules(project, [new])

      assert [^new] = Sqlite.modules(project)
    end

    test "clears modules by path before storing the given ones", %{project: project} do
      kept = {"/ebin/Elixir.Kept.beam", "Elixir.Kept", :app, %{functions: [], macros: []}}

      reread =
        {"/ebin/Elixir.Reread.beam", "Elixir.Reread", :app,
         %{functions: [{"run", 0}], macros: []}}

      removed =
        {"/ebin/Elixir.Removed.beam", "Elixir.Removed", :app, %{functions: [], macros: []}}

      updated =
        {"/ebin/Elixir.Reread.beam", "Elixir.Reread", :app,
         %{functions: [{"run", 1}], macros: []}}

      assert :ok = Sqlite.replace_modules(project, [kept, reread, removed])

      assert :ok =
               Sqlite.update_modules(project, [updated], [
                 "/ebin/Elixir.Reread.beam",
                 "/ebin/Elixir.Removed.beam"
               ])

      assert Enum.sort(Sqlite.modules(project)) == Enum.sort([kept, updated])
    end

    test "keeps modules when entries are replaced", %{project: project} do
      module = {"/ebin/Elixir.Kept.beam", "Elixir.Kept", :app, %{functions: [], macros: []}}

      assert :ok = Sqlite.replace_modules(project, [module])
      assert :ok = Sqlite.replace_all(project, [])

      assert [^module] = Sqlite.modules(project)
    end
  end

  describe "find_by_caller/5" do
    @tag :tmp_dir
    test "adds the caller index to an existing database without losing entries", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "orders'_%/file.ex")

      entry = %Entry{
        id: 1,
        subject: "Payments.charge/1",
        caller: "Orders.odd'_%/1",
        path: path,
        range: range(1, 1, 19),
        type: {:function, :usage},
        subtype: :reference,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [entry])
      assert :ok = stop_supervised!(:sqlite)

      {:ok, conn} = Exqlite.Basic.open(Sqlite.database_path(project, runtime_versions))

      try do
        # Simulate a persisted database created before the caller index was added.
        result = Exqlite.Basic.exec(conn, "DROP INDEX defs_caller_idx")
        assert {:ok, [], _columns} = Exqlite.Basic.rows(result)
      after
        Exqlite.Basic.close(conn)
      end

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :stale} = Sqlite.prepare(pid)

      stored = stored(entry)

      assert [^stored] =
               Sqlite.find_by_caller(project, entry.caller, entry.path, :_, :reference)

      assert [] = Sqlite.find_by_caller(project, "Orders.oddX_%/1", entry.path, :_, :reference)

      {:ok, conn} = Exqlite.Basic.open(Sqlite.database_path(project, runtime_versions))

      try do
        result =
          Exqlite.Basic.exec(conn, "SELECT name FROM sqlite_master WHERE name = ?", [
            "defs_caller_idx"
          ])

        assert {:ok, [["defs_caller_idx"]], _columns} = Exqlite.Basic.rows(result)
      after
        Exqlite.Basic.close(conn)
      end
    end
  end

  describe "find_by_subjects/4" do
    setup %{project: project, runtime_versions: runtime_versions} do
      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      :ok
    end

    @tag :tmp_dir
    test "matches exact subjects without collapsing clauses or duplicating entries", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "orders.ex")

      first = %Entry{
        id: 1,
        subject: "Orders.checkout/1",
        path: path,
        type: {:function, :public},
        subtype: :definition,
        block_id: :root
      }

      second = %{first | id: 2}
      other = %{first | id: 3, subject: "Jobs.retry/1", path: Path.join(tmp_dir, "jobs.ex")}
      other_path = %{first | id: 4, path: Path.join(tmp_dir, "other/orders.ex")}

      reference = %{
        first
        | id: 5,
          subtype: :reference,
          type: {:function, :usage},
          range: range(1, 1, 19),
          caller: "Jobs.retry/1"
      }

      macro = %{first | id: 6, type: {:macro, :public}}
      other_arity = %{first | id: 7, subject: "Orders.checkout/2"}
      literal = %{first | id: 8, subject: "odd'_%/0"}
      module = %{first | id: 9, subject: Orders, type: :module}

      assert :ok =
               Sqlite.replace_all(project, [
                 first,
                 second,
                 other,
                 other_path,
                 reference,
                 macro,
                 other_arity,
                 literal,
                 module
               ])

      subjects = ["Jobs.retry/1", "Orders.checkout/1", "Orders.checkout/1", "Missing.function/0"]

      assert [^first, ^second, ^other, ^other_path] =
               project
               |> Sqlite.find_by_subjects(subjects, {:function, :public}, :definition)
               |> Enum.sort_by(& &1.id)

      stored_reference = stored(reference)

      {[^stored_reference], definitions} =
        project
        |> Sqlite.find_by_subjects(subjects, :_, :_)
        |> Enum.split_with(&(&1.subtype == :reference))

      assert [^first, ^second, ^other, ^other_path, ^macro] = Enum.sort_by(definitions, & &1.id)

      assert [^stored_reference] = Sqlite.find_by_subjects(project, subjects, :_, :reference)
      assert [^literal] = Sqlite.find_by_subjects(project, ["odd'_%/0"], :_, :_)
      assert [^module] = Sqlite.find_by_subjects(project, [Orders, "Orders"], :_, :_)
      assert [] = Sqlite.find_by_subjects(project, ["Orders.checkout"], :_, :_)
      assert [] = Sqlite.find_by_subjects(project, [], :_, :_)
    end

    test "batches subjects within the parameter limit and retains matches from every batch", %{
      project: project
    } do
      subjects = Enum.map(1..32_767, &"Generated.function_#{&1}/0")

      entries =
        for id <- [1, 32_765, 32_767] do
          %Entry{
            id: id,
            subject: "Generated.function_#{id}/0",
            path: "/generated.ex",
            type: {:function, :public},
            subtype: :definition,
            block_id: :root
          }
        end

      assert :ok = Sqlite.replace_all(project, entries)
      subjects = subjects ++ ["Generated.function_1/0"]

      for {type, subtype} <- [
            {:_, :_},
            {{:function, :public}, :_},
            {:_, :definition},
            {{:function, :public}, :definition}
          ] do
        assert ^entries =
                 project
                 |> Sqlite.find_by_subjects(subjects, type, subtype)
                 |> Enum.sort_by(& &1.id)
      end
    end
  end

  describe "find_by_ids/4" do
    test "preserves input order", %{project: project, runtime_versions: runtime_versions} do
      one = %Entry{
        id: 1,
        subject: One,
        path: "/file.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      two = %Entry{
        id: 2,
        subject: Two,
        path: "/file.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      three = %Entry{
        id: 3,
        subject: Three,
        path: "/file.ex",
        type: :module,
        subtype: :definition,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [one, two, three])

      assert [^three, ^one, ^three] = Sqlite.find_by_ids(project, [3, 1, 3], :_, :definition)
    end
  end

  describe "replace_all/2 with a remote call" do
    test "stores the call's module reference inside the call and reads both back", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      document = Forge.Document.new("file:///call.ex", "  Target.Mod.run(1)\n", 1)
      call_range = Range.new(Position.new(document, 1, 3), Position.new(document, 1, 20))
      module_range = Range.new(Position.new(document, 1, 3), Position.new(document, 1, 13))

      call = %Entry{
        id: 1,
        path: "/call.ex",
        subject: "Target.Mod.run/1",
        type: {:function, :usage},
        subtype: :reference,
        caller: "Caller.go/0",
        block_id: 7,
        range: call_range
      }

      module = %Entry{
        id: 2,
        path: "/call.ex",
        subject: Target.Mod,
        type: :module,
        subtype: :reference,
        block_id: 7,
        range: module_range
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [call, module])

      {:ok, conn} = Exqlite.Basic.open(Sqlite.database_path(project, runtime_versions))

      result =
        Exqlite.Basic.exec(conn, """
        SELECT modules.text, names.text, callers.text
        FROM refs
        JOIN names AS modules ON modules.id = refs.module_id
        JOIN names ON names.id = refs.name_id
        JOIN names AS callers ON callers.id = refs.caller_id
        """)

      assert {:ok, [["Target.Mod.", "run/1", "Caller.go/0"]], _columns} =
               Exqlite.Basic.rows(result)

      result = Exqlite.Basic.exec(conn, "SELECT COUNT(*) FROM names")
      assert {:ok, [[3]], _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      assert [found_call] = Sqlite.find_by_subject(project, "Target.Mod.run/1", :_, :reference)
      assert found_call == stored(call)

      assert [found_module] = Sqlite.find_by_subject(project, Target.Mod, :module, :reference)
      assert found_module == stored(module)
      assert found_module.caller == nil

      assert [^found_call, ^found_module] =
               Sqlite.find_by_paths(project, ["/call.ex"], :_, :reference)

      assert [^found_module] = Sqlite.find_by_prefix(project, "Target.M", :module, :reference)
      assert [^found_call] = Sqlite.find_by_caller(project, "Caller.go/0", "/call.ex", :_, :_)
      assert Sqlite.path_to_ids(project) == %{"/call.ex" => 2}
    end
  end

  describe "replace_all/2 with qualified and unqualified calls of one function" do
    test "keeps both occurrences in one row and reads a module reference only for the qualified one",
         %{project: project, runtime_versions: runtime_versions} do
      document = Forge.Document.new("file:///calls.ex", "  Target.Mod.run(1)\n  run(2)\n", 1)

      reference = fn id, type, subject, line, from, to ->
        %Entry{
          id: id,
          path: "/calls.ex",
          subject: subject,
          type: type,
          subtype: :reference,
          caller: "Caller.go/0",
          block_id: :root,
          range: Range.new(Position.new(document, line, from), Position.new(document, line, to))
        }
      end

      qualified = reference.(1, {:function, :usage}, "Target.Mod.run/1", 1, 3, 20)
      module = %{reference.(2, :module, Target.Mod, 1, 3, 13) | caller: nil}
      unqualified = reference.(3, {:function, :usage}, "Target.Mod.run/1", 2, 3, 9)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [qualified, module, unqualified])

      {:ok, conn} = Exqlite.Basic.open(Sqlite.database_path(project, runtime_versions))
      result = Exqlite.Basic.exec(conn, "SELECT length(occurrences) FROM refs")
      assert {:ok, [[72]], _columns} = Exqlite.Basic.rows(result)
      assert :ok = Exqlite.Basic.close(conn)

      assert Sqlite.find_by_subject(project, "Target.Mod.run/1", :_, :reference) ==
               Enum.map([qualified, unqualified], &stored/1)

      assert Sqlite.find_by_subject(project, Target.Mod, :module, :reference) == [stored(module)]
      assert Sqlite.path_to_ids(project) == %{"/calls.ex" => 3}
    end
  end

  describe "replace_all/2 with a remote call after non-ASCII text" do
    test "keeps the client's columns for the call and its module reference", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      prefix = "  \"h😀llo\" <> "
      document = Forge.Document.new("file:///utf16.ex", prefix <> "Target.Mod.run(1)\n", 1)
      call_start = String.length(prefix) + 1
      module_end = call_start + String.length("Target.Mod")
      call_end = call_start + String.length("Target.Mod.run(1)")
      position = &Position.new(document, 1, &1)

      call = %Entry{
        id: 1,
        path: "/utf16.ex",
        subject: "Target.Mod.run/1",
        type: {:function, :usage},
        subtype: :reference,
        caller: "Caller.go/0",
        block_id: :root,
        range: Range.new(position.(call_start), position.(call_end))
      }

      module = %Entry{
        id: 2,
        path: "/utf16.ex",
        subject: Target.Mod,
        type: :module,
        subtype: :reference,
        block_id: :root,
        range: Range.new(position.(call_start), position.(module_end))
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [call, module])

      utf16 = fn %Position{} = original ->
        {:ok, %{character: character}} = Expert.Protocol.Conversions.to_lsp(original)
        character
      end

      assert [found_call] = Sqlite.find_by_subject(project, "Target.Mod.run/1", :_, :reference)
      assert [found_module] = Sqlite.find_by_subject(project, Target.Mod, :module, :reference)

      assert found_call.range.start.utf16_character == utf16.(call.range.start)
      assert found_call.range.end.utf16_character == utf16.(call.range.end)
      assert found_module.range.start.utf16_character == utf16.(module.range.start)
      assert found_module.range.end.utf16_character == utf16.(module.range.end)

      assert found_module.range.end.utf16_character - found_module.range.start.utf16_character ==
               10

      assert found_module.range.end.character - found_module.range.start.character == 10
      assert found_module.range.start.utf16_character == found_module.range.start.character
    end
  end

  describe "apply_index_update/3 with references to a shared subject" do
    test "keeps the name ids of rows written earlier, across a restart", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      document = Forge.Document.new("file:///shared.ex", "  Shared.Mod.run(1)\n", 1)
      range = Range.new(Position.new(document, 1, 3), Position.new(document, 1, 20))

      reference = fn id, path ->
        %Entry{
          id: id,
          path: path,
          subject: "Shared.Mod.run/1",
          type: {:function, :usage},
          subtype: :reference,
          caller: "Caller.go/0",
          block_id: :root,
          range: range
        }
      end

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      assert :ok =
               Sqlite.replace_all(project, [
                 reference.(1, "/first.ex"),
                 reference.(2, "/second.ex")
               ])

      names_before = fn ->
        {:ok, conn} = Exqlite.Basic.open(Sqlite.database_path(project, runtime_versions))
        result = Exqlite.Basic.exec(conn, "SELECT id, text FROM names ORDER BY id")
        {:ok, rows, _columns} = Exqlite.Basic.rows(result)
        :ok = Exqlite.Basic.close(conn)
        rows
      end

      names = names_before.()
      assert length(names) == 3

      :ok = stop_supervised!(:sqlite)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :stale} = Sqlite.prepare(pid)
      assert {:ok, []} = Sqlite.apply_index_update(project, [reference.(3, "/second.ex")], [])

      assert names == names_before.()

      assert ["/first.ex", "/second.ex"] =
               project
               |> Sqlite.find_by_subject("Shared.Mod.run/1", :_, :reference)
               |> Enum.map(& &1.path)
               |> Enum.sort()

      assert [%Entry{path: "/second.ex"}] =
               Sqlite.find_by_caller(project, "Caller.go/0", "/second.ex", :_, :_)
    end
  end

  describe "search_definitions/4" do
    setup %{project: project, runtime_versions: runtime_versions} do
      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      :ok
    end

    @tag :tmp_dir
    test "ranks equal names first, then shorter names", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "lib/shop.ex")

      replace_definitions(project, [
        {"Shop.Carts", :module, path},
        {"Shop.Orders.cart/1", {:function, :public}, path},
        {"Shop.Cart", :module, path},
        {"Cart", :module, path},
        {"Shop.Orders.add_cart_item/2", {:function, :public}, path}
      ])

      assert matching_subjects(project, "cart") == [
               "Cart",
               "Shop.Orders.cart/1",
               "Shop.Cart",
               "Shop.Carts",
               "Shop.Orders.add_cart_item/2"
             ]
    end

    @tag :tmp_dir
    test "leaves out functions that only match by their module", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "lib/shop.ex")

      replace_definitions(project, [
        {"Shop.Cart.total/1", {:function, :public}, path},
        {"Shop.Orders.cart/1", {:function, :public}, path}
      ])

      assert matching_subjects(project, "cart") == ["Shop.Orders.cart/1"]
    end

    @tag :tmp_dir
    test "matches a module by any part of its name", %{project: project, tmp_dir: tmp_dir} do
      replace_definitions(project, [{"Shop.Orders", :module, Path.join(tmp_dir, "lib/shop.ex")}])

      assert matching_subjects(project, "shop") == ["Shop.Orders"]
      assert matching_subjects(project, "shord") == ["Shop.Orders"]
    end

    @tag :tmp_dir
    test "matches a term with a dot against whole subjects", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "lib/shop.ex")

      replace_definitions(project, [
        {"Shop.Orders.cart/1", {:function, :public}, path},
        {"Shop.Carts.cart/1", {:function, :public}, path},
        {"Blog.Orders.cart/1", {:function, :public}, path},
        {"Shop.Orders", :module, path}
      ])

      assert matching_subjects(project, "Orders.cart") == [
               "Blog.Orders.cart/1",
               "Shop.Orders.cart/1"
             ]

      assert matching_subjects(project, "Shop.Orders") == ["Shop.Orders", "Shop.Orders.cart/1"]
    end

    @tag :tmp_dir
    test "matches the typed characters in order", %{project: project, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "lib/foo.ex")

      replace_definitions(project, [
        {"Foo.other/0", {:function, :public}, path},
        {"Foo.toss/0", {:function, :public}, path}
      ])

      assert matching_subjects(project, "otr") == ["Foo.other/0"]
    end

    @tag :tmp_dir
    test "ranks contiguous matches, then matches that start the name", %{
      project: project,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "lib/foo.ex")

      replace_definitions(project, [
        {"Foo.motor/0", {:function, :public}, path},
        {"Deep.Nested.Module.other_thing/1", {:function, :public}, path},
        {"Foo.motr/0", {:function, :public}, path},
        {"Foo.MOTR", :module, path},
        {"Bar.Outer", :module, path}
      ])

      assert matching_subjects(project, "otr") == [
               "Foo.motr/0",
               "Foo.MOTR",
               "Bar.Outer",
               "Deep.Nested.Module.other_thing/1",
               "Foo.motor/0"
             ]
    end

    @tag :tmp_dir
    test "matches regardless of case", %{project: project, tmp_dir: tmp_dir} do
      replace_definitions(project, [{"Foo.Bar", :module, Path.join(tmp_dir, "lib/bar.ex")}])

      assert matching_subjects(project, "bar") == ["Foo.Bar"]
      assert matching_subjects(project, "BAR") == ["Foo.Bar"]
    end

    @tag :tmp_dir
    test "filters by type before applying the limit", %{project: project, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "lib/foo.ex")
      functions = for number <- 1..300, do: {"Foo.bar#{number}/0", {:function, :public}, path}

      replace_definitions(project, [{"Foo.Bars", :module, path} | functions])

      assert matching_subjects(project, "bar", type: :module) == ["Foo.Bars"]
    end

    @tag :tmp_dir
    test "leaves out definitions under the excluded roots", %{project: project, tmp_dir: tmp_dir} do
      deps = Path.join(tmp_dir, "deps")

      replace_definitions(project, [
        {"Foo.Bar", :module, Path.join(tmp_dir, "lib/bar.ex")},
        {"Dep.Bar", :module, Path.join(deps, "dep/lib/bar.ex")}
      ])

      assert matching_subjects(project, "bar", excluded_roots: [deps]) == ["Foo.Bar"]
    end

    @tag :tmp_dir
    test "returns at most 256 definitions", %{project: project, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "lib/foo.ex")

      replace_definitions(
        project,
        for(number <- 1..300, do: {"Foo.bar#{number}/0", {:function, :public}, path})
      )

      assert length(matching_subjects(project, "bar")) == 256
    end

    @tag :tmp_dir
    test "matches % and _ literally", %{project: project, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "lib/foo.ex")

      replace_definitions(project, [
        {"Foo.a_b/0", {:function, :public}, path},
        {"Foo.axb/0", {:function, :public}, path}
      ])

      assert matching_subjects(project, "a_b") == ["Foo.a_b/0"]
      assert matching_subjects(project, "%") == []
    end

    defp replace_definitions(project, definitions) do
      entries =
        for {{subject, type, path}, id} <- Enum.with_index(definitions, 1) do
          %Entry{
            id: id,
            subject: subject,
            path: path,
            type: type,
            subtype: :definition,
            block_id: :root
          }
        end

      assert :ok = Sqlite.replace_all(project, entries)
    end

    defp matching_subjects(project, term, opts \\ []) do
      project
      |> Sqlite.search_definitions(
        term,
        Keyword.get(opts, :type, :_),
        Keyword.get(opts, :excluded_roots, [])
      )
      |> Enum.map(& &1.subject)
    end
  end

  describe "find_by_paths/4" do
    test "chunks path lists that exceed SQLite's variable limit", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      paths = Enum.map(1..32_767, &"/generated/#{&1}.ex")

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert [] = Sqlite.find_by_paths(project, paths, :module, :definition)
    end
  end

  describe "find_by_subject/4" do
    @tag :tmp_dir
    test "finds only the definition with the given subject", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      path = Path.join(tmp_dir, "lib/foo.ex")

      replace_definitions(project, [
        {"Foo.Bar", :module, path},
        {"Foo.Bar.baz/1", {:function, :public}, path},
        {"Foo.Bar.Qux", :module, path}
      ])

      assert [%Entry{subject: "Foo.Bar", type: :module}] =
               Sqlite.find_by_subject(project, "Foo.Bar", :_, :definition)
    end
  end

  describe "find_module_names/2" do
    @tag :tmp_dir
    test "returns the names that follow the prefix", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "lib/shop.ex")

      definitions = [
        {Shop.Cart, :module, :definition},
        {Shop.Cart, :module, :definition},
        {Shop.Cart.Item, :module, :definition},
        {Shop.Cart, :struct, :definition},
        {Shop.Order, :module, :reference},
        {Shopping, :module, :definition}
      ]

      entries =
        for {{subject, type, subtype}, id} <- Enum.with_index(definitions, 1) do
          %Entry{
            id: id,
            path: path,
            range: range(id, 1, 10),
            subject: subject,
            type: type,
            subtype: subtype,
            block_id: :root
          }
        end

      pid =
        start_supervised!(%{
          id: {:sqlite, :module_names},
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.insert(project, entries)

      assert Enum.sort(Sqlite.find_module_names(project, "")) == ["Shop", "Shopping"]
      assert Sqlite.find_module_names(project, "Shop.") == ["Shop.Cart"]
    end
  end

  describe "find_in_module/3" do
    @tag :tmp_dir
    test "finds the definitions of the module and not of its nested modules", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "lib/shop.ex")

      entries =
        for {subject, id} <-
              Enum.with_index(
                ["Shop.get/1", "Shop.list/0", "Shop.Cart.get/1", "Shopping.get/1"],
                1
              ) do
          %Entry{
            id: id,
            path: path,
            range: range(id, 1, 10),
            subject: subject,
            type: {:function, :public},
            subtype: :definition,
            block_id: :root
          }
        end

      pid =
        start_supervised!(%{
          id: {:sqlite, :in_module},
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.insert(project, entries)

      subjects = fn prefix ->
        project |> Sqlite.find_in_module("Shop", prefix) |> Enum.map(& &1.subject) |> Enum.sort()
      end

      assert subjects.("") == ["Shop.get/1", "Shop.list/0"]
      assert subjects.("ge") == ["Shop.get/1"]
    end
  end

  describe "find_by_prefix/4" do
    @tag :tmp_dir
    test "finds entries matching prefix", %{
      project: project,
      runtime_versions: runtime_versions,
      tmp_dir: tmp_dir
    } do
      enum_path = Path.join(tmp_dir, "lib/enum.ex")

      foo_path = Path.join(tmp_dir, "lib/foo.ex")

      map = %Entry{
        id: 1,
        path: enum_path,
        range: range(1, 1, 20),
        subject: "Enum.map/2",
        type: {:function, :usage},
        subtype: :reference,
        block_id: :root
      }

      map_every = %Entry{
        id: 2,
        path: enum_path,
        range: range(2, 1, 29),
        subject: "Enum.map_every/3",
        type: {:function, :usage},
        subtype: :reference,
        block_id: :root
      }

      foo_bar = %Entry{
        id: 3,
        path: foo_path,
        range: range(1, 1, 11),
        subject: "Foo_bar/1",
        type: {:function, :usage},
        subtype: :reference,
        block_id: :root
      }

      foo_xbar = %Entry{
        id: 4,
        path: foo_path,
        range: range(2, 1, 11),
        subject: "FooXbar/1",
        type: {:function, :usage},
        subtype: :reference,
        block_id: :root
      }

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, [map, map_every, foo_bar, foo_xbar])

      [map, map_every, foo_bar] = Enum.map([map, map_every, foo_bar], &stored/1)

      assert [^map] = Sqlite.find_by_prefix(project, "Enum.map/", :_, :_)
      assert [^map, ^map_every] = Sqlite.find_by_prefix(project, "Enum.map", :_, :_)
      assert [^foo_bar] = Sqlite.find_by_prefix(project, "Foo_", :_, :_)
      assert [] = Sqlite.find_by_prefix(project, "NonExistent", :_, :_)
    end

    test "matches ASCII and Unicode function names by their exact prefixes", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      entries =
        ["wien", "wieża", "wieść", "wiesz", "więcej", "Wieża"]
        |> Enum.with_index(1)
        |> Enum.map(fn {name, id} ->
          %Entry{
            id: id,
            path: "/lib/unicode.ex",
            subject: "Unicode.#{name}/0",
            type: {:function, :public},
            subtype: :definition,
            block_id: :root
          }
        end)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, entries)

      for {prefix, names} <- [
            {"wie", ["wien", "wieża", "wieść", "wiesz"]},
            {"wież", ["wieża"]},
            {"wieś", ["wieść"]},
            {"wien", ["wien"]},
            {"wieża", ["wieża"]},
            {"wieść", ["wieść"]},
            {"wieź", []}
          ] do
        subjects = Enum.map(names, &"Unicode.#{&1}/0")
        expected = Enum.filter(entries, &(&1.subject in subjects))

        actual =
          Sqlite.find_by_prefix(project, "Unicode.#{prefix}", {:function, :public}, :definition)

        assert Enum.sort_by(actual, & &1.id) == Enum.sort_by(expected, & &1.id),
               "unexpected matches for prefix #{inspect(prefix)}"
      end
    end

    test "matches Unicode prefixes whose byte successor is not valid UTF-8", %{
      project: project,
      runtime_versions: runtime_versions
    } do
      entries =
        ["żółć", "ÿield", "þield", "żółty"]
        |> Enum.with_index(1)
        |> Enum.map(fn {name, id} ->
          %Entry{
            id: id,
            path: "/lib/unicode.ex",
            subject: "Unicode.#{name}/0",
            type: {:function, :public},
            subtype: :definition,
            block_id: :root
          }
        end)

      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)
      assert :ok = Sqlite.replace_all(project, entries)

      for {prefix, names} <- [{"ż", ["żółć", "żółty"]}, {"ÿ", ["ÿield"]}] do
        # ż and ÿ end in 0xBF, so incrementing the last byte yields an invalid UTF-8 bound.
        subjects = Enum.map(names, &"Unicode.#{&1}/0")
        expected = Enum.filter(entries, &(&1.subject in subjects))

        actual = Sqlite.find_by_prefix(project, "Unicode.#{prefix}", :_, :_)
        assert Enum.sort_by(actual, & &1.id) == Enum.sort_by(expected, & &1.id)
      end
    end
  end

  describe "integration entries" do
    setup %{project: project, runtime_versions: runtime_versions} do
      pid =
        start_supervised!(%{
          id: :sqlite,
          start: {Sqlite, :start_link, [project, [runtime_versions: runtime_versions]]}
        })

      assert {:ok, :empty} = Sqlite.prepare(pid)

      path = Path.join(System.tmp_dir!(), "integration.ex")
      entry = Entry.integration(path, "test", :dsl, Integration.Owner, %{option: "value"})

      {:ok, entry: entry}
    end

    test "are found by subject and prefix only as integrations", %{
      project: project,
      entry: entry
    } do
      prefix = Entry.integration_subject_prefix("test", :dsl)

      assert :ok = Sqlite.replace_all(project, [entry])

      assert [entry] == Sqlite.find_by_subject(project, entry.subject, :metadata, :integration)
      assert [entry] == Sqlite.find_by_prefix(project, prefix, :metadata, :integration)
      assert [] == Sqlite.find_by_subject(project, entry.subject, :_, :definition)
      assert [] == Sqlite.find_by_subject(project, entry.subject, :_, :reference)
    end

    test "are replaced with the rest of their file", %{project: project, entry: entry} do
      assert :ok = Sqlite.replace_all(project, [entry])
      assert Map.has_key?(Sqlite.path_to_ids(project), entry.path)

      update = fn _write_batch -> {:ok, :updated} end

      assert {:ok, _deleted_ids, :updated} =
               Sqlite.apply_index_update(project, update, [entry.path])

      assert [] == Sqlite.find_by_subject(project, entry.subject, :metadata, :integration)
    end

    test "stay when the source of their file is updated", %{project: project, entry: entry} do
      assert :ok = Sqlite.replace_all(project, [entry])

      assert {:ok, _deleted_ids} = Sqlite.apply_index_update(project, [], [entry.path])

      assert [entry] == Sqlite.find_by_subject(project, entry.subject, :metadata, :integration)
    end
  end
end
