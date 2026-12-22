defmodule Expert.Project.MixProjectTest do
  use ExUnit.Case

  alias Expert.Project.MixProject
  alias Forge.Project

  @tag :tmp_dir
  test "reads runtime versions for a bare project", %{tmp_dir: root} do
    project = root |> Forge.Document.Path.to_uri() |> Project.bare()
    assert {:ok, versions} = MixProject.runtime_versions(project)
    assert versions == Forge.VM.Versions.current()
  end

  @tag :tmp_dir
  test "reads runtime versions even when mix.exs fails", %{tmp_dir: root} do
    File.write!(Path.join(root, "mix.exs"), "raise \"mix.exs must not run\"")
    project = root |> Forge.Document.Path.to_uri() |> Project.new()
    assert {:ok, versions} = MixProject.runtime_versions(project)
    assert versions == Forge.VM.Versions.current()
  end

  @tag :tmp_dir
  test "reads the user development build configuration after output from mix.exs", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "mix.exs"), """
    IO.puts("output from mix.exs")
    defmodule ConfigurationTest.MixProject do
      use Mix.Project
      def project, do: [app: :example, version: "0.1.0", build_path: "custom_build"]
    end
    """)

    project = root |> Forge.Document.Path.to_uri() |> Project.new()
    assert {:ok, config} = MixProject.configuration(project)
    assert config.config[:app] == :example
    assert config.env == :dev
    assert config.build_path == Path.join(root, "custom_build/dev")
    assert config.elixirc_paths == {:ok, [Path.join(root, "lib")]}
  end

  @tag :tmp_dir
  test "reads the user development build configuration before output from mix.exs", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "mix.exs"), """
    System.at_exit(fn _status -> IO.puts("output from mix.exs") end)
    defmodule ConfigurationTest.MixProject do
      use Mix.Project
      def project, do: [app: :example, version: "0.1.0"]
    end
    """)

    project = root |> Forge.Document.Path.to_uri() |> Project.new()
    assert {:ok, config} = MixProject.configuration(project)
    assert config.config[:app] == :example
  end

  @tag :tmp_dir
  test "reads the elixirc_paths of each umbrella app", %{tmp_dir: root} do
    File.write!(Path.join(root, "mix.exs"), """
    defmodule UmbrellaConfigurationTest.MixProject do
      use Mix.Project
      def project, do: [apps_path: "apps"]
    end
    """)

    File.mkdir_p!(Path.join(root, "apps/child"))

    File.write!(Path.join(root, "apps/child/mix.exs"), """
    defmodule UmbrellaConfigurationTest.Child.MixProject do
      use Mix.Project
      def project, do: [app: :child, version: "0.1.0", elixirc_paths: ["lib", "gen"]]
    end
    """)

    project = root |> Forge.Document.Path.to_uri() |> Project.new()
    assert {:ok, config} = MixProject.configuration(project)

    assert config.elixirc_paths ==
             {:ok,
              [
                Path.join(root, "apps/child/lib"),
                Path.join(root, "apps/child/gen")
              ]}
  end

  @tag :tmp_dir
  test "reads an umbrella when one of its apps has a failing mix.exs", %{tmp_dir: root} do
    File.write!(Path.join(root, "mix.exs"), """
    defmodule FailingUmbrellaAppTest.MixProject do
      use Mix.Project
      def project, do: [apps_path: "apps"]
    end
    """)

    File.mkdir_p!(Path.join(root, "apps/failing"))

    File.write!(Path.join(root, "apps/failing/mix.exs"), """
    defmodule FailingUmbrellaAppTest.Failing.MixProject do
      use Mix.Project
      def project, do: raise("failing mix.exs")
    end
    """)

    project = root |> Forge.Document.Path.to_uri() |> Project.new()
    assert {:ok, config} = MixProject.configuration(project)
    assert config.apps_paths == %{failing: "apps/failing"}
  end
end
