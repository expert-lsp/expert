defmodule Engine.CodeIntelligence.DefinitionTest do
  use ExUnit.Case, async: false

  import Forge.Test.CursorSupport
  import Forge.Test.RangeSupport

  alias Engine.CodeIntelligence.Definition
  alias Forge.Ast
  alias Forge.Document

  setup_all do
    start_supervised!(Document.Store)
    :ok
  end

  @tag :tmp_dir
  test "finds a variable in the document it is given, whatever the store holds for its uri", %{
    tmp_dir: tmp_dir
  } do
    uri = Document.Path.to_uri(Path.join(tmp_dir, "template.eex"))
    :ok = Document.Store.open(uri, "<% x = 1 %><%= x %>", 1)
    {position, document} = pop_cursor("\nx = 1\n|x", as: :document, document: uri)

    assert {:ok, location} = Definition.definition(Ast.analyze(document), position)
    assert decorate(location.document, location.range) == "«x» = 1"
  end
end
