Mix.install([:jason])

versions = [
  %{elixir: "1.20", otp: "29", os: "ubuntu-latest"},
  %{elixir: "1.19", otp: "28", os: "ubuntu-latest"},
  %{elixir: "1.18.4", otp: "28", os: "ubuntu-latest"},
  %{elixir: "1.18", otp: "27", os: "ubuntu-latest"},
  %{elixir: "1.18", otp: "26", os: "ubuntu-latest"},
  %{elixir: "1.17", otp: "27", os: "ubuntu-latest"},
  %{elixir: "1.17", otp: "26", os: "ubuntu-latest"},
  %{elixir: "1.16", otp: "26", os: "ubuntu-latest"}
]

windows_partitions = 4

expert_windows_matrix =
  for partition <- 1..windows_partitions do
    %{
      elixir: "1.20.0",
      otp: "29.0.1",
      project: "expert",
      os: "windows-2022",
      partition: partition,
      partitions: windows_partitions
    }
  end

expert_matrix =
  [%{elixir: "1.20.0", otp: "29.0.1", project: "expert", os: "ubuntu-latest"}] ++
    expert_windows_matrix ++
    for version <- tl(versions) do
      Map.put(version, :project, "expert")
    end

engine_matrix =
  for version <- versions do
    Map.put(version, :project, "engine")
  end ++
    [
      %{elixir: "1.20.0", otp: "29.0.1", project: "engine", os: "windows-2022"}
    ]

other_project_matrix =
  for project <- ["forge"], version <- versions do
    Map.put(version, :project, project)
  end

%{
  include: engine_matrix ++ other_project_matrix ++ expert_matrix
}
|> Jason.encode!(pretty: true)
|> then(&File.write!(".github/matrix.json", &1))
