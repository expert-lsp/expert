defmodule Engine.Completion.Modules do
  @moduledoc """
  Module candidates from the code path and the document.
  """

  alias Engine.Completion.Context
  alias Engine.Module.Loader
  alias Forge.Completion.Candidate

  @doc """
  Returns the modules that complete an alias.

  `written` is the alias text before the cursor, such as `Enum`, `Project.Str` or
  `__MODULE__.Sub`. The module before the last dot is complete, the last segment is
  the hint.
  """
  def complete(context, written) do
    {parent, [hint]} = written |> String.split(".") |> Enum.split(-1)

    case parent do
      [] ->
        aliased =
          for {[as], module} <- context.cursor_env.aliases,
              name = Atom.to_string(as),
              Candidate.matches?(name, hint),
              do: {name, module}

        nested(context, "", hint, aliased)

      ["__MODULE__" | rest] ->
        case Context.current_module(context, rest) do
          {:ok, module} -> nested(context, inspect(module) <> ".", hint)
          :error -> []
        end

      segments ->
        nested(context, inspect(Context.expand_alias(context, segments)) <> ".", hint)
    end
  end

  @doc """
  Returns the modules directly under `prefix`, and what to look up in the index.
  """
  def nested(context, prefix, hint, aliased \\ []) do
    nested =
      for {segment, module?} <- next_segments(prefix),
          Candidate.matches?(segment, hint) do
        module = Module.concat([prefix <> segment])

        if module?,
          do: module_candidate(segment, module),
          else: %Candidate.Module{name: segment, full_name: inspect(module), metadata: %{}}
      end

    aliased = for {name, module} <- aliased, do: module_candidate(name, module)

    Enum.uniq_by(aliased ++ nested ++ written_nested(context, prefix, hint), & &1.full_name) ++
      [{:modules, prefix, hint}]
  end

  # Returns the next segment of each module name under `prefix`, and whether
  # the name ends there
  defp next_segments(prefix) do
    for "Elixir." <> name <- Engine.Modules.names(),
        String.starts_with?(name, prefix),
        not Forge.Namespace.Module.prefixed?("Elixir." <> name),
        reduce: %{} do
      segments ->
        [segment | nested] =
          name |> String.replace_prefix(prefix, "") |> String.split(".", parts: 2)

        Map.update(segments, segment, nested == [], &(&1 or nested == []))
    end
  end

  defp written_nested(context, prefix, hint) do
    for {module, _code} <- context.modules,
        full_name = inspect(module),
        String.starts_with?(full_name, prefix),
        name = String.replace_prefix(full_name, prefix, ""),
        Candidate.matches?(name, hint) do
      kind =
        if Context.field_names(context, module) == [],
          do: Candidate.Module,
          else: Candidate.Struct

      struct(kind, name: name, full_name: full_name, metadata: %{})
    end
  end

  defp module_candidate(name, module) do
    kind = if Loader.ensure_loaded?(module), do: module_kind(module), else: Candidate.Module

    struct(kind, name: name, full_name: inspect(module), metadata: %{})
  end

  @doc """
  Returns the Erlang modules.
  """
  def erlang(hint) do
    for name <- Engine.Modules.names(),
        not String.starts_with?(name, "Elixir."),
        Candidate.matches?(name, hint),
        module = name |> String.to_atom() |> inspect(),
        do: %Candidate.Module{name: module, full_name: module, metadata: %{}}
  end

  defp module_kind(module) do
    cond do
      function_exported?(module, :__protocol__, 1) -> Candidate.Protocol
      function_exported?(module, :__struct__, 0) -> Candidate.Struct
      function_exported?(module, :behaviour_info, 1) -> Candidate.Behaviour
      true -> Candidate.Module
    end
  end
end
