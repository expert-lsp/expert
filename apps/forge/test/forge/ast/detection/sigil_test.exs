defmodule Forge.Ast.Detection.SigilTest do
  use Forge.Test.DetectionCase,
    for: Forge.Ast.Detection.Sigil,
    assertions: [[:sigils, :*]]

  test "is detected if a sigil is keyword values" do
    assert_detected ~q/def func(string: ~s"«value»", atom: :value2, int: 6, float: 2.0, list: [1, 2], tuple: {3, 4}) do/
  end

  test "detects sigil text before the closing quote, but not after it" do
    for source <- [
          ~S(~s"value"),
          ~S(~s""),
          ~S(~s"before #{value} after"),
          ~S(~S"before #{value} after")
        ] do
      document = Forge.Document.new("file:///sigil.ex", source, 1)
      analysis = Forge.Ast.analyze(document)
      closing_column = String.length(source)

      before_quote = Forge.Document.Position.new(document, 1, closing_column)
      after_quote = Forge.Document.Position.new(document, 1, closing_column + 1)

      assert @context.detected?(analysis, before_quote)
      refute @context.detected?(analysis, after_quote)
    end
  end
end
