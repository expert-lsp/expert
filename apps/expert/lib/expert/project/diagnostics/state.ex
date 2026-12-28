defmodule Expert.Project.Diagnostics.State do
  alias Forge.Diagnostic
  alias Forge.Document
  alias Forge.Project

  require Logger

  defmodule Entry do
    defstruct build_number: 0, diagnostics: []

    def new(build_number) when is_integer(build_number) do
      %__MODULE__{build_number: build_number, diagnostics: MapSet.new()}
    end

    def new(build_number, diagnostic) do
      %__MODULE__{build_number: build_number, diagnostics: MapSet.new([diagnostic])}
    end

    def add(%__MODULE__{} = entry, build_number, diagnostic) do
      cond do
        build_number < entry.build_number ->
          entry

        build_number > entry.build_number ->
          new(build_number, diagnostic)

        true ->
          %__MODULE__{entry | diagnostics: MapSet.put(entry.diagnostics, diagnostic)}
      end
    end

    def diagnostics(%__MODULE__{} = entry) do
      Enum.to_list(entry.diagnostics)
    end
  end

  defstruct project: nil,
            entries_by_uri: %{},
            file_entries_by_uri: %{},
            extension_diagnostics: %{}

  def new(%Project{} = project) do
    %__MODULE__{project: project}
  end

  def get(%__MODULE__{} = state, source_uri) do
    project_diagnostics =
      state.entries_by_uri
      |> Map.get(source_uri, Entry.new(0))
      |> Entry.diagnostics()

    file_diagnostics =
      state.file_entries_by_uri
      |> Map.get(source_uri, Entry.new(0))
      |> Entry.diagnostics()

    extension_diagnostics =
      Enum.flat_map(state.extension_diagnostics, fn {_source, diagnostics_by_uri} ->
        Map.get(diagnostics_by_uri, source_uri, [])
      end)

    project_diagnostics ++ file_diagnostics ++ extension_diagnostics
  end

  def diagnostics_by_uri(%__MODULE__{} = state) do
    uris =
      state.entries_by_uri
      |> Map.keys()
      |> MapSet.new()
      |> MapSet.union(MapSet.new(Map.keys(state.file_entries_by_uri)))

    Map.new(uris, &{&1, get(state, &1)})
  end

  def reset_build_numbers(%__MODULE__{} = state) do
    %__MODULE__{
      state
      | entries_by_uri: reset_entry_build_numbers(state.entries_by_uri),
        file_entries_by_uri: reset_entry_build_numbers(state.file_entries_by_uri)
    }
  end

  def clear(%__MODULE__{} = state, source_uri) do
    file_entries = Map.put(state.file_entries_by_uri, source_uri, Entry.new(0))

    %__MODULE__{state | file_entries_by_uri: file_entries}
  end

  @doc """
  Replaces all the diagnostics of a source, in every file.
  Returns the uris of the old and the new diagnostics.
  """
  def replace_extension_diagnostics(%__MODULE__{} = state, source, diagnostics_by_uri) do
    previous = Map.get(state.extension_diagnostics, source, %{})
    uris = previous |> Map.merge(diagnostics_by_uri) |> Map.keys()
    {uris, put_in(state.extension_diagnostics[source], diagnostics_by_uri)}
  end

  @doc "Clears the diagnostics of an extension in a file, except those of the kept handlers."
  def clear_extension_diagnostics(%__MODULE__{} = state, app, source_uri, kept_handlers) do
    extension_diagnostics =
      Map.new(state.extension_diagnostics, fn {source, diagnostics_by_uri} ->
        if elem(source, 0) == app and elem(source, 1) not in kept_handlers,
          do: {source, Map.delete(diagnostics_by_uri, source_uri)},
          else: {source, diagnostics_by_uri}
      end)

    %__MODULE__{state | extension_diagnostics: extension_diagnostics}
  end

  @doc "Clears the diagnostics of every extension. Returns the uris that had them."
  def clear_extension_diagnostics(%__MODULE__{} = state) do
    uris =
      for {_source, diagnostics_by_uri} <- state.extension_diagnostics,
          {uri, _diagnostics} <- diagnostics_by_uri,
          uniq: true,
          do: uri

    {uris, %__MODULE__{state | extension_diagnostics: %{}}}
  end

  def clear_stale_project_diagnostics(%__MODULE__{} = state, source_uri) do
    case Document.Store.fetch(source_uri) do
      {:ok, %Document{dirty?: true}} ->
        entries_by_uri =
          Map.put(state.entries_by_uri, source_uri, Entry.new(0))

        %__MODULE__{state | entries_by_uri: entries_by_uri}

      _ ->
        state
    end
  end

  @doc """
  Clears project diagnostics for saved files, regardless of extension.
  Keeps diagnostics for unsaved files and file diagnostics for open scripts.
  """
  def clear_all_flushed(%__MODULE__{} = state) do
    entries_by_uri = clear_flushed(state.entries_by_uri, & &1.dirty?)

    file_entries_by_uri =
      clear_flushed(state.file_entries_by_uri, &keep_file_diagnostics?(&1, state.project))

    %__MODULE__{state | entries_by_uri: entries_by_uri, file_entries_by_uri: file_entries_by_uri}
  end

  def add(%__MODULE__{} = state, build_number, %Diagnostic{} = diagnostic) do
    entries_by_uri = add_to_entries(state.entries_by_uri, build_number, diagnostic)

    %__MODULE__{state | entries_by_uri: entries_by_uri}
  end

  def add(%__MODULE__{} = state, _build_number, other) do
    Logger.error("Invalid diagnostic: #{inspect(other)}")
    state
  end

  def add_file(%__MODULE__{} = state, build_number, %Diagnostic{} = diagnostic) do
    file_entries_by_uri = add_to_entries(state.file_entries_by_uri, build_number, diagnostic)

    %__MODULE__{state | file_entries_by_uri: file_entries_by_uri}
  end

  def add_file(%__MODULE__{} = state, _build_number, unknown) do
    Logger.error("Tried to add #{inspect(unknown)} as a diagnostic.")
    state
  end

  defp add_to_entries(entries_by_uri, build_number, diagnostic) do
    Map.update(
      entries_by_uri,
      diagnostic.uri,
      Entry.new(build_number, diagnostic),
      fn entry ->
        Entry.add(entry, build_number, diagnostic)
      end
    )
  end

  defp clear_flushed(entries_by_uri, keep_diagnostics?) do
    Map.new(entries_by_uri, fn {uri, %Entry{} = entry} ->
      with true <- Document.Store.open?(uri),
           {:ok, %Document{} = document} <- Document.Store.fetch(uri),
           true <- keep_diagnostics?.(document) do
        {uri, entry}
      else
        _ ->
          {uri, Entry.new(0)}
      end
    end)
  end

  defp reset_entry_build_numbers(entries_by_uri) do
    Map.new(entries_by_uri, fn {uri, %Entry{} = entry} ->
      {uri, %Entry{entry | build_number: 0}}
    end)
  end

  defp keep_file_diagnostics?(%Document{} = document, project) do
    project_file? =
      Path.basename(document.path) == "mix.exs" or document.uri == project.mix_exs_uri

    document.dirty? or (script_file?(document) and not project_file?)
  end

  defp script_file?(document) do
    Path.extname(document.path) == ".exs"
  end
end
