defmodule Expert.Provider.RenameErrorTest do
  use ExUnit.Case, async: true

  alias Expert.Provider.RenameError

  describe "message/1" do
    test "explains that the project is still being indexed" do
      assert RenameError.message(:index_not_ready) ==
               "Cannot rename yet: the project is still being indexed."
    end

    test "explains that the search index could not be queried" do
      message = RenameError.message({:search_failed, :timeout})

      assert message =~ "search index"
      assert message =~ ":timeout"
    end

    test "explains that the new name is invalid" do
      message = RenameError.message({:invalid_name, "Foo"})

      assert message =~ ~s("Foo" is not a valid function name)
    end
  end
end
