defmodule Expert.Integrations.EExTest do
  use ExUnit.Case, async: true

  alias Expert.Integrations.EEx

  test "keeps the code of earlier tags in the delegated source" do
    request = request("<% import Enum, only: [map: 2] %>\n<%= ma| %>")

    assert %{delegate: %{source: "   import Enum, only: [map: 2] ; \n    ma ; "}} =
             EEx.complete(request)
  end

  test "blanks the text around the code of each tag" do
    request = request("a <%= foo %> b <%= ba| %>")

    assert %{delegate: %{source: "      foo ;        ba ; "}} = EEx.complete(request)
  end

  test "keeps blocks closed across tags and lines" do
    request = request("<%= for x <- xs do %>\n  <%= x| %>\n<% end %>")

    assert %{delegate: %{source: source}} = EEx.complete(request)
    assert source == "    for x <- xs do ; \n      x ; \n   end ; "
    assert {:ok, _quoted} = Code.string_to_quoted(source)
  end

  test "drops the comment that ends a tag" do
    request = request("<% # note %><%= ma| %>")

    assert %{delegate: %{source: "                ma ; "}} = EEx.complete(request)
  end

  test "keeps the comments on the other lines of a tag" do
    request = request("<% a # one\n   b # two %><%= ma| %>")

    assert %{delegate: %{source: "   a # one\n   b ;           ma ; "}} = EEx.complete(request)
  end

  test "has no completions in the comment that ends a tag" do
    request = request("<% # no|te %>")
    assert %{mode: :override, items: [], incomplete?: false} = EEx.complete(request)
  end

  test "writes no separator for a tag without code" do
    request = request("<%= a %><% %><%= b| %>")

    assert %{delegate: %{source: "    a ;          b ; "}} = EEx.complete(request)
  end

  test "counts a multi-byte character as one column" do
    assert EEx.complete(request("<p>é</p><%= Enum.ma| %>")) ==
             EEx.complete(request("<p>e</p><%= Enum.ma| %>"))
  end

  test "completes inside an unclosed tag" do
    request = request("<%= fo|")

    assert %{delegate: %{source: "    fo;"}} = EEx.complete(request)
  end

  test "ignores cursor positions outside EEx expressions" do
    request = request("template text|")
    assert %{mode: :override, items: [], incomplete?: false} = EEx.complete(request)
  end

  defp request(source) do
    [before, after_cursor] = String.split(source, "|", parts: 2)
    lines = String.split(before, "\n")

    %{
      language_id: "eex",
      source: before <> after_cursor,
      position: %{
        line: length(lines),
        character: length(String.to_charlist(List.last(lines))) + 1
      }
    }
  end
end
