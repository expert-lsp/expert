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

    test "explains that the new module name is invalid" do
      message = RenameError.message({:invalid_module_name, "my_app.Users"})

      assert message =~ ~s("my_app.Users" is not a valid module name)
    end

    test "explains that the new module name is taken" do
      assert RenameError.message({:module_already_exists, "MyApp.Accounts"}) ==
               "Cannot rename: the module `MyApp.Accounts` already exists"
    end

    test "explains that the renamed file would replace another file" do
      message = RenameError.message({:file_already_exists, "lib/my_app/accounts.ex"})

      assert message =~ "lib/my_app/accounts.ex already exists"
    end

    test "explains that a nested module would leave its enclosing module" do
      document = Forge.Document.new("file:///lib/my_app.ex", "defmodule MyApp do\nend\n", 1)
      position = Forge.Document.Position.new(document, 2, 1)
      range = Forge.Document.Range.new(position, position)
      message = RenameError.message({:nested_declaration, "lib/my_app.ex", range})

      assert message =~ "lib/my_app.ex:2 is nested in another module"
    end
  end
end
