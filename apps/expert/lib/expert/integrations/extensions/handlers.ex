defmodule Expert.Integrations.Extensions.Handlers do
  @moduledoc false

  alias Expert.Integrations.SemanticMetadata.Positions
  alias Forge.Diagnostic
  alias Forge.Document

  @severities [:error, :warning, :information, :hint]

  def delay(registrations, default) do
    registrations
    |> Enum.map(fn
      %{"delay" => delay} when is_integer(delay) and delay >= 0 -> delay
      _registration -> default
    end)
    |> Enum.max(fn -> default end)
  end

  def diagnostic(%Document{} = document, app, diagnostic) do
    case Map.merge(%{severity: :warning, source: app}, diagnostic) do
      %{range: range, message: message, severity: severity, source: source}
      when is_binary(message) and severity in @severities and is_binary(source) ->
        range = Positions.to_range(document, range)
        Diagnostic.new(document.uri, range, message, severity, source)
    end
  end
end
