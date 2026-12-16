defmodule Extension do
  Module.register_attribute(__MODULE__, :expert_extension, accumulate: true, persist: true)

  @expert_extension {:expert_extension_v1,
                     %{
                       facets: %{
                         initialize: [{__MODULE__, :initialize, 1}],
                         did_open: [
                           %{
                             handler: {__MODULE__, :lint, 1},
                             documents: [%{language_id: "elixir"}]
                           }
                         ]
                       }
                     }}

  def initialize(%{projects: projects}), do: :persistent_term.put(__MODULE__, projects)

  def lint(_request) do
    [%{app: app}] = :persistent_term.get(__MODULE__)
    range = %{start: %{line: 1, character: 1}, end: %{line: 1, character: 5}}
    %{diagnostics: [%{range: range, message: "opened in #{app}"}]}
  end
end
