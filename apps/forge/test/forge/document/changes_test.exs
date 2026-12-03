defmodule Forge.Document.ChangesTest do
  use ExUnit.Case, async: true

  alias Forge.Document
  alias Forge.Document.Changes

  setup do
    document = Document.new("file:///changes.ex", "hello", 3)

    edit =
      Document.Edit.new(
        "bye",
        Document.Range.new(
          Document.Position.new(document, 1, 1),
          Document.Position.new(document, 1, 6)
        )
      )

    {:ok, document: document, edit: edit}
  end

  describe "new/2" do
    test "defaults the version to the document version", %{document: document, edit: edit} do
      changes = Changes.new(document, [edit])

      assert changes.document == document
      assert changes.edits == [edit]
      assert changes.version == 3
    end
  end

  describe "new/3" do
    test "carries an explicit version", %{document: document, edit: edit} do
      assert Changes.new(document, [edit], 7).version == 7
    end

    test "carries a nil version for documents unknown to the client", %{
      document: document,
      edit: edit
    } do
      assert Changes.new(document, [edit], nil).version == nil
    end
  end
end
