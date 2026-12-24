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
                         ],
                         did_compile: [%{handler: {__MODULE__, :compiled, 1}, delay: 100}]
                       }
                     }}

  def initialize(%{projects: projects}), do: :persistent_term.put(__MODULE__, projects)

  def lint(_request) do
    [%{app: app}] = :persistent_term.get(__MODULE__)
    range = %{start: %{line: 1, character: 1}, end: %{line: 1, character: 5}}
    %{diagnostics: [%{range: range, message: "opened in #{app}"}]}
  end

  def compiled(%{apps: [%{app: app, path: path, ebin: ebin}]}) do
    true = File.exists?(Path.join(ebin, "Elixir.Extension.beam"))
    range = %{start: %{line: 1, character: 1}, end: %{line: 1, character: 10}}
    path = Path.join(path, "lib/extension.ex")
    %{diagnostics: [%{path: path, range: range, message: "compiled #{app}"}]}
  end
end
