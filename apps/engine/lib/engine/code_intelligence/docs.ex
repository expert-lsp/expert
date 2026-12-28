defmodule Engine.CodeIntelligence.Docs do
  @moduledoc """
  Utilities for fetching documentation for a compiled module.
  """

  alias Engine.Modules
  alias Forge.CodeIntelligence.Docs

  @doc """
  Fetches known documentation for the given module.

  ## Options

    * `:exclude_hidden` - if `true`, returns `{:error, :hidden}` for
      modules that have been marked as hidden using `@moduledoc false`.
      Defaults to `false`.

  """
  @spec for_module(module(), [opt]) :: {:ok, Docs.t()} | {:error, any()}
        when opt: {:exclude_hidden, boolean()}
  def for_module(module, opts) when is_atom(module) do
    exclude_hidden? = Keyword.get(opts, :exclude_hidden, false)

    with {:ok, beam} <- Modules.ensure_beam(module),
         {:ok, docs} <- parse_docs(module, beam) do
      if docs.doc == :hidden and exclude_hidden? do
        {:error, :hidden}
      else
        {:ok, docs}
      end
    end
  end

  defp parse_docs(module, beam) do
    case Modules.fetch_docs(beam) do
      {:ok, raw_entry} ->
        defs = get_defs(beam)

        docs =
          module
          |> Docs.from_docs_v1(raw_entry, defs)
          |> Map.update!(:functions_and_macros, &add_private_defs(module, &1, defs.spec))

        {:ok, docs}

      _ ->
        {:error, :no_docs}
    end
  end

  defp get_defs(beam) do
    spec_defs = beam |> Modules.get_specs() |> group_defs()
    callback_defs = beam |> Modules.get_callbacks() |> group_defs()
    type_defs = beam |> Modules.get_types() |> group_defs()

    %{spec: spec_defs, callback: callback_defs, type: type_defs}
  end

  defp group_defs(defs) do
    Enum.group_by(
      defs,
      fn {kind, name, arity, _formatted} -> {kind, name, arity} end,
      fn {_kind, _name, _arity, formatted} -> formatted end
    )
  end

  defp add_private_defs(module, entries, defs) do
    for {{_kind, name, arity} = def, formatted} <- defs, reduce: entries do
      entries ->
        entry = Docs.Entry.from_private(module, def, formatted)

        Map.update(entries, name, [entry], fn list ->
          if Enum.find_value(list, &(&1.arity == arity)),
            do: list,
            else: [entry | list]
        end)
    end
  end
end
