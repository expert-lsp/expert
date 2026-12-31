defmodule Engine.CodeIntelligence.Definition do
  alias ElixirSense.Core.Introspection
  alias ElixirSense.Providers.Definition.Locator
  alias ElixirSense.Providers.Location, as: ElixirSenseLocation
  alias Engine.CodeIntelligence.Definition.ArityFallback
  alias Engine.CodeIntelligence.Entity
  alias Engine.ManagerApi
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Env
  alias Forge.Completion.Candidate
  alias Forge.Document
  alias Forge.Document.Location
  alias Forge.Document.Position
  alias Forge.Formats
  alias Forge.Search.Indexer.Entry
  alias Forge.Text

  require Logger

  @spec definition(Document.t() | Analysis.t(), Position.t()) ::
          {:ok, [Location.t()]} | {:error, String.t()}
  def definition(%Document{} = document, %Position{} = position) do
    with {:ok, _, analysis} <- Document.Store.fetch(document.uri, :analysis),
         do: definition(analysis, position)
  end

  def definition(%Analysis{} = analysis, %Position{} = position) do
    case Entity.resolve(analysis, position) do
      {:ok, entity, _range} -> fetch_definition(entity, analysis, position)
      error -> field_definition(analysis, position, error)
    end
  end

  # The struct of `user` in `user.name` is in the candidates after `user.`
  defp field_definition(%Analysis{} = analysis, %Position{} = position, error) do
    with {:ok, %{context: {:dot, _value, field}, end: {line, column}}} <-
           Ast.surround_context(analysis, position),
         after_dot = Position.new(analysis.document, line, column - length(field)),
         {:ok, env} <- Env.new(Engine.get_project(), analysis, after_dot),
         {candidates, _lookups} = Engine.Completion.complete(env),
         name = List.to_string(field),
         [_ | _] = locations <-
           for(
             %Candidate.StructField{name: ^name, origin: origin} <- candidates,
             location <- indexed_locations({:struct, Module.concat([origin])}),
             do: location
           ) do
      case locations do
        [location] -> {:ok, location}
        locations -> {:ok, locations}
      end
    else
      _no_struct -> error
    end
  end

  defp fetch_definition(resolved, %Analysis{} = analysis, %Position{} = position)
       when elem(resolved, 0) in [:struct, :module, :call] do
    maybe_fallback_to_elixir_sense(resolved, indexed_locations(resolved), analysis, position)
  end

  defp fetch_definition(_, %Analysis{} = analysis, %Position{} = position) do
    elixir_sense_definition(analysis, position)
  end

  @spec entity_definition(Entity.resolved(), Document.t()) ::
          {:ok, Location.t() | [Location.t()] | nil} | {:error, String.t()}
  def entity_definition(resolved, %Document{} = document) do
    case indexed_locations(resolved) do
      [] ->
        with {:ok, nil} <- resolved |> source_location() |> parse_location(document) do
          elixir_sense_definitions_for_other_arities(resolved, document)
        end

      [location] ->
        {:ok, location}

      locations ->
        {:ok, locations}
    end
  end

  defp indexed_locations({type, entity}) when type in [:struct, :module] do
    module = Formats.module(entity)

    case ManagerApi.search_store_exact(Engine.get_project(), module,
           type: type,
           subtype: :definition
         ) do
      {:ok, entries} ->
        for entry <- entries,
            result = to_location(entry),
            match?({:ok, _}, result) do
          {:ok, location} = result
          location
        end

      _ ->
        []
    end
  end

  defp indexed_locations({:call, module, function, arity}) do
    mfa = Formats.mfa(module, function, arity)

    definitions =
      mfa
      |> query_search_index(subtype: :definition)
      |> expand_definitions()

    locations =
      for entry <- definitions,
          result = to_location(entry),
          match?({:ok, _}, result) do
        {:ok, location} = result
        location
      end

    case locations do
      [] ->
        prefix = "#{Formats.module(module)}.#{function}/"

        definitions =
          prefix
          |> query_search_index_by_prefix(subtype: :definition)
          |> expand_definitions()
          |> Enum.sort_by(&arity_from_subject/1)

        for entry <- definitions,
            result = to_location(entry),
            match?({:ok, _}, result) do
          {:ok, location} = result
          location
        end
        # A function with default arguments is indexed under several arities
        # that all point at the same definition, so dedupe by source range.
        |> Enum.uniq_by(&{&1.document.uri, &1.range})

      locations ->
        locations
    end
  end

  defp indexed_locations(_resolved), do: []

  defp source_location({type, module}) when type in [:struct, :module],
    do: ElixirSenseLocation.find_mod_fun_source(module, nil, :any)

  defp source_location({:call, module, function, arity}),
    do: ElixirSenseLocation.find_mod_fun_source(module, function, arity)

  defp source_location({:type, module, type, arity}),
    do: ElixirSenseLocation.find_type_source(module, type, arity)

  defp maybe_fallback_to_elixir_sense(resolved, locations, analysis, position) do
    case locations do
      [] ->
        Logger.info("No definition found for #{inspect(resolved)} with Indexer.")

        analysis = Engine.CodeIntelligence.Heex.maybe_normalize(analysis, position)

        case elixir_sense_definition(analysis, position) do
          {:ok, nil} ->
            elixir_sense_definitions_for_other_arities(resolved, analysis.document)

          result ->
            result
        end

      [location] ->
        {:ok, location}

      _ ->
        {:ok, locations}
    end
  end

  defp elixir_sense_definition(%Analysis{} = analysis, %Position{} = position) do
    location =
      case Entity.sigil_lookup(analysis, position) do
        {:ok, context, env, metadata} ->
          Locator.find(context, env, metadata)

        :error ->
          analysis.document
          |> Document.to_string()
          |> ElixirSense.definition(position.line, position.character)
      end

    parse_location(location, analysis.document)
  end

  defp elixir_sense_definitions_for_other_arities(
         {:call, module, function, requested_arity},
         document
       )
       when is_atom(module) and not is_nil(module) do
    locations =
      module
      |> Introspection.get_exports()
      |> ArityFallback.other_arities(function, requested_arity)
      |> Enum.flat_map(fn arity ->
        module
        |> ElixirSenseLocation.find_mod_fun_source(function, arity)
        |> parse_location(document)
        |> case do
          {:ok, location} when not is_nil(location) -> [location]
          _ -> []
        end
      end)
      |> Enum.uniq_by(&{&1.document.uri, &1.range})

    case locations do
      [] -> {:ok, nil}
      [location] -> {:ok, location}
      locations -> {:ok, locations}
    end
  end

  defp elixir_sense_definitions_for_other_arities(_, _document), do: {:ok, nil}

  defp parse_location(%ElixirSenseLocation{} = location, document) do
    %{file: file, line: line, column: column, type: type} = location

    with {:ok, document} <- location_document(file, document),
         {:ok, text} <- Document.fetch_text_at(document, line) do
      {line, column} = maybe_move_cursor_to_next_token(type, document, line, column)
      range = to_precise_range(document, text, line, column)
      {:ok, Location.new(range, document)}
    else
      {:error, :not_fetched} ->
        {:ok, nil}

      _ ->
        {:error,
         "Could not open source file or fetch line text: #{inspect(file || document.path)}"}
    end
  end

  defp parse_location(nil, _) do
    {:ok, nil}
  end

  # ElixirSense leaves `file` nil for a location in the document itself. A delegated
  # document has the uri of the stored one but other text, so we keep the one we were given.
  defp location_document(file, %Document{path: path} = document) when file in [nil, path],
    do: {:ok, document}

  defp location_document(file, _document) do
    with {:ok, project_file} <- Engine.Mix.fetch_project_file(file),
         do: project_file |> Document.Path.ensure_uri() |> Document.Store.open_temporary()
  end

  defp maybe_move_cursor_to_next_token(type, document, line, column)
       when type in [:function, :module, :macro] do
    position = Position.new(document, line, column)

    with {:ok, zipper} <- Ast.zipper_at(document, position),
         zipper = Sourceror.Zipper.next(zipper),
         %{node: {entity_name, meta, _}} <- zipper do
      meta =
        if entity_name == :when do
          %{node: {_entity_name, meta, _}} = Sourceror.Zipper.next(zipper)
          meta
        else
          meta
        end

      {meta[:line], meta[:column]}
    else
      _ ->
        {line, column}
    end
  end

  defp maybe_move_cursor_to_next_token(_, _, line, column), do: {line, column}

  defp to_precise_range(%Document{} = document, text, line, column) do
    case Code.Fragment.surround_context(text, {line, column}) do
      %{begin: start_pos, end: end_pos} ->
        Entity.to_range(document, start_pos, end_pos)

      _ ->
        # If the column is 1, but the code doesn't start on the first column, which isn't what we want.
        # The cursor will be placed to the left of the actual definition.
        column = if column == 1, do: Text.count_leading_spaces(text) + 1, else: column
        pos = {line, column}
        Entity.to_range(document, pos, pos)
    end
  end

  defp to_location(entry) do
    uri = Document.Path.ensure_uri(entry.path)

    case Document.Store.open_temporary(uri) do
      {:ok, document} ->
        {:ok, Location.new(entry.range, document)}

      _ ->
        :error
    end
  end

  defp query_search_index(subject, condition) do
    case ManagerApi.search_store_exact(Engine.get_project(), subject, condition) do
      {:ok, entries} ->
        entries

      _ ->
        []
    end
  end

  defp query_search_index_by_prefix(prefix, condition) do
    case ManagerApi.search_store_prefix(Engine.get_project(), prefix, condition) do
      {:ok, entries} ->
        entries

      _ ->
        []
    end
  end

  defp expand_definitions(entries) do
    entries
    |> Stream.flat_map(fn entry ->
      case entry do
        %Entry{metadata: %{via: :use, original_mfa: mfa}} ->
          case query_search_index(mfa, subtype: :definition) do
            [] -> [entry]
            definitions -> definitions
          end

        %Entry{
          type: {:function, :delegate},
          metadata: %{original_mfa: mfa}
        } ->
          query_search_index(mfa, subtype: :definition) ++ [entry]

        _ ->
          [entry]
      end
    end)
    |> Enum.uniq_by(& &1.subject)
  end

  defp arity_from_subject(%Entry{subject: subject}) do
    subject
    |> String.split("/")
    |> List.last()
    |> Integer.parse()
    |> case do
      {arity, _} -> arity
      :error -> :infinity
    end
  end
end
