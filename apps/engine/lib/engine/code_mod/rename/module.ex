defmodule Engine.CodeMod.Rename.Module do
  @moduledoc """
  Handles module renaming logic.

  This module is responsible for:
  - Recognizing if a position is at a module definition
  - Preparing the rename range
  - Executing the rename across all references
  """
  import Forge.Document.Line

  alias Engine.Analyzer
  alias Engine.CodeIntelligence.Entity
  alias Engine.CodeMod.Aliases
  alias Engine.CodeMod.Rename
  alias Engine.CodeMod.Rename.Entry
  alias Engine.CodeMod.Rename.Index
  alias Engine.CodeMod.Rename.Module
  alias Forge.Ast
  alias Forge.Ast.Analysis
  alias Forge.Ast.Analysis.Scope
  alias Forge.Document
  alias Forge.Document.Edit
  alias Forge.Document.Position
  alias Forge.Document.Range
  alias Forge.Formats
  alias Forge.Result

  @module_defining_forms [:defmodule, :defprotocol]

  @doc """
  Prepares the rename operation by returning the module and the range to be renamed.
  """
  @spec prepare(Analysis.t(), Position.t()) ::
          {:ok, {:module, module()}, Range.t()} | {:error, :not_a_module | :not_renamable}
  def prepare(%Analysis{} = analysis, %Position{} = position) do
    with {:ok, {:module, _module}, _range} <- resolve(analysis, position) do
      {module, range} = surround_the_whole_module(analysis, position)

      if cursor_at_declaration?(analysis, position, range) do
        {:ok, {:module, module}, range}
      else
        {:error, :not_renamable}
      end
    end
  end

  @doc """
  Executes the rename operation, returning a list of document changes.
  """
  @spec rename(Analysis.t(), Range.t(), String.t(), module(), boolean()) ::
          {:ok, [Document.Changes.t()]}
          | {:error,
             {:module_already_exists, String.t()}
             | {:file_already_exists, Path.t()}
             | {:stale_reference, Path.t(), Range.t()}
             | {:nested_declaration, Path.t(), Range.t()}
             | Index.error()}
  def rename(%Analysis{} = analysis, %Range{} = old_range, new_name, module, rename_files?) do
    {to_be_renamed, replacement} = old_range |> range_text() |> Module.Diff.diff(new_name)
    old_name = Formats.module(module)
    target_name = String.replace_suffix(old_name, to_be_renamed, replacement)

    declaration = %Entry{
      path: analysis.document.path,
      subject: old_name,
      range: old_range,
      edit_range: old_range,
      subtype: :definition
    }

    with :ok <- ensure_indexed(declaration),
         :ok <- ensure_destination_available(old_name, target_name),
         {:ok, entries, analyses} <- current_entries(old_name, analysis),
         {:ok, declarations} <- other_declarations(entries, declaration, old_name, target_name) do
      references =
        for %Entry{subtype: :reference} = entry <- entries,
            entry <- module_part(entry, old_name),
            do: entry

      [declaration | references]
      |> adjust_range_for_exacts(
        analyses,
        module,
        to_be_renamed,
        replacement,
        new_name,
        target_name
      )
      |> Enum.concat(declarations)
      |> Enum.group_by(&Document.Path.ensure_uri(&1.path))
      |> Enum.sort_by(fn {uri, _entries} -> uri end)
      |> Result.map_ok(fn {uri, entries} ->
        analysis = Map.fetch!(analyses, uri)
        to_document_changes(analysis, entries, old_name, target_name, rename_files?)
      end)
    end
  end

  # when the index doesn't have this declaration it doesn't have its references
  # either, and we would only rename the declaration
  defp ensure_indexed(%Entry{path: path, range: range} = declaration) do
    with {:ok, definitions} <-
           Index.exact(Engine.get_project(), declaration.subject, subtype: :definition) do
      indexed? =
        Enum.any?(definitions, fn definition ->
          Document.Path.ensure_path(definition.path) == path and
            definition.range.start.line == range.start.line and
            definition.range.start.character == range.start.character
        end)

      if indexed?, do: :ok, else: {:error, {:stale_reference, path, range}}
    end
  end

  defp ensure_destination_available(name, name), do: :ok

  defp ensure_destination_available(source_name, target_name) do
    with {:ok, source_definitions} <- definitions(source_name),
         {:ok, destination_definitions} <- definitions(target_name) do
      moving_names =
        for definition <- source_definitions,
            name = Formats.module(definition.subject),
            Aliases.renamed_module?(name, source_name),
            into: MapSet.new(),
            do: name

      produced_names =
        MapSet.new(moving_names, &String.replace_prefix(&1, source_name, target_name))

      collision =
        Enum.reduce(destination_definitions, nil, fn definition, collision ->
          name = Formats.module(definition.subject)

          if MapSet.member?(produced_names, name) and not MapSet.member?(moving_names, name),
            do: min(name, collision || name),
            else: collision
        end)

      if collision do
        {:error, {:module_already_exists, collision}}
      else
        :ok
      end
    end
  end

  # protocols are indexed with their own type
  defp definitions(prefix) do
    project = Engine.get_project()

    with {:ok, modules} <- Index.prefix(project, prefix, type: :module, subtype: :definition),
         {:ok, protocols} <-
           Index.prefix(project, prefix, type: {:protocol, :definition}, subtype: :definition) do
      {:ok, modules ++ protocols}
    end
  end

  defp resolve(%Analysis{} = analysis, %Position{} = position) do
    case Entity.resolve(analysis, position) do
      {:ok, {module_or_struct, module}, range} when module_or_struct in [:struct, :module] ->
        {:ok, {:module, module}, range}

      _ ->
        {:error, :not_a_module}
    end
  end

  defp cursor_at_declaration?(analysis, position, rename_range) do
    with {:ok, path} <- Ast.path_at(analysis, position),
         {_, _, [name | _]} <- module_declaration(path),
         {:ok, declaration_range} <- Forge.Ast.Range.fetch(name, analysis.document) do
      rename_range == declaration_range
    else
      _ -> false
    end
  end

  defp module_declaration(path) do
    Enum.find(
      path,
      &match?({form, _, [_ | _]} when form in @module_defining_forms, &1)
    )
  end

  defp surround_the_whole_module(analysis, position) do
    # When renaming occurs, we want users to be able to choose any place in the defining module,
    # not just the last local module, like: `defmodule |Foo.Bar do` also works.
    {:ok, %{end: {_end_line, end_character}}} = Ast.surround_context(analysis, position)
    end_position = %{position | character: end_character - 1}
    {:ok, {:module, module}, range} = resolve(analysis, end_position)
    {module, range}
  end

  defp rows(old_name) do
    project = Engine.get_project()

    with {:ok, exact} <- Index.exact(project, old_name, type: :module, subtype: :reference),
         {:ok, descendants} <-
           Index.prefix(project, old_name <> ".", type: :module, subtype: :reference),
         {:ok, definitions} <- definitions(old_name) do
      rows =
        Enum.filter(
          descendants ++ definitions,
          &Aliases.renamed_module?(Formats.module(&1.subject), old_name)
        )

      {:ok, exact ++ rows}
    end
  end

  defp current_entries(old_name, %Analysis{} = declaration_analysis) do
    declaration_uri = Document.Path.ensure_uri(declaration_analysis.document.path)

    with {:ok, rows} <- rows(old_name),
         {:ok, results} <-
           rows
           |> Enum.group_by(&Document.Path.ensure_uri(&1.path))
           |> Map.put_new(declaration_uri, [])
           |> Result.map_ok(fn
             {^declaration_uri, rows} ->
               document_entries(declaration_uri, declaration_analysis, rows, old_name)

             {uri, [first | _] = rows} ->
               case Rename.Function.load_analysis(first.path) do
                 {:ok, analysis} -> document_entries(uri, analysis, rows, old_name)
                 :error -> {:error, {:stale_reference, first.path, first.range}}
               end
           end) do
      {analyses, entries} = Enum.unzip(results)
      {:ok, Enum.concat(entries), Map.new(analyses)}
    end
  end

  defp document_entries(uri, %Analysis{} = analysis, rows, old_name) do
    {definitions, references} = Enum.split_with(rows, &(&1.subtype == :definition))

    with {:ok, references} <- Result.map_ok(references, &current_reference(analysis, &1)) do
      declarations = if definitions == [], do: [], else: declarations(analysis, old_name)
      {:ok, {{uri, analysis}, references ++ declarations}}
    end
  end

  # references in the index don't have their source text, so we expand the name at
  # their range in the current document and compare it with their subject
  defp current_reference(%Analysis{document: document} = analysis, row) do
    range =
      Range.new(
        Position.new(document, row.range.start.line, row.range.start.character),
        Position.new(document, row.range.end.line, row.range.end.character)
      )

    with true <- range.start.valid? and range.end.valid?,
         {:ok, segments} <- alias_segments(range_text(range)),
         {:ok, module} <- Analyzer.expand_alias(segments, analysis, range.start),
         subject = Formats.module(row.subject),
         true <- Formats.module(module) == subject do
      {:ok,
       %Entry{
         path: row.path,
         subject: subject,
         range: range,
         edit_range: range,
         subtype: :reference
       }}
    else
      _ -> {:error, {:stale_reference, row.path, row.range}}
    end
  end

  defp alias_segments(text) do
    case Ast.from(text) do
      {:ok, {:__aliases__, _, segments}, _comments} -> {:ok, segments}
      {:ok, {:__MODULE__, _, _} = current_module, _comments} -> {:ok, [current_module]}
      _ -> :error
    end
  end

  # definitions in the index can come from compiled modules and point at no defmodule,
  # so we read the declarations from the document
  defp declarations(%Analysis{document: document} = analysis, old_name) do
    {_ast, declarations} =
      Macro.prewalk(analysis.ast, [], fn
        {form, _, [{:__aliases__, _, segments} = name | _]} = declaration, declarations
        when form in @module_defining_forms ->
          with {:ok, range} <- Ast.Range.fetch(name, document),
               {:ok, module} <- Analyzer.expand_alias(segments, analysis, range.start),
               subject = Formats.module(module),
               true <- Aliases.renamed_module?(subject, old_name) do
            entry = %Entry{
              path: document.path,
              subject: subject,
              range: range,
              edit_range: range,
              subtype: :definition
            }

            {declaration, [entry | declarations]}
          else
            _ -> {declaration, declarations}
          end

        node, declarations ->
          {node, declarations}
      end)

    declarations
  end

  defp maybe_rename_file(_analysis, _entries, false), do: {:ok, nil}

  defp maybe_rename_file(analysis, entries, true) do
    case Enum.find(entries, &(&1.subtype == :definition)) do
      nil ->
        {:ok, nil}

      entry ->
        case Rename.File.maybe_rename(analysis, entry, entry.replacement) do
          {:error, _reason} = error -> error
          rename_file -> {:ok, rename_file}
        end
    end
  end

  defp other_declarations(entries, %Entry{} = declaration, old_name, target_name) do
    declarations =
      for %Entry{subtype: :definition} = entry <- entries,
          {entry.path, entry.range} != {declaration.path, declaration.range},
          do: entry

    with {:ok, declarations} <-
           Result.map_ok(declarations, &rename_declaration(&1, old_name, target_name)) do
      {:ok, Enum.reject(declarations, &(&1.replacement == range_text(&1.range)))}
    end
  end

  # nested declarations are written relative to their enclosing module, so their
  # new name has to stay in it
  defp rename_declaration(%Entry{} = entry, old_name, target_name) do
    written = range_text(entry.range)
    relative = String.replace_prefix(written, "__MODULE__.", "")
    current_module = String.replace_suffix(written, relative, "")
    enclosing = String.replace_suffix("." <> entry.subject, "." <> relative, "")
    new_subject = "." <> String.replace_prefix(entry.subject, old_name, target_name)

    new_enclosing =
      if Aliases.renamed_module?(enclosing, "." <> old_name),
        do: String.replace_prefix(enclosing, "." <> old_name, "." <> target_name),
        else: enclosing

    cond do
      # declarations written through an alias with `as:` keep their name
      enclosing == "." <> entry.subject ->
        {:ok, %{entry | replacement: written}}

      String.starts_with?(new_subject, new_enclosing <> ".") ->
        relative = String.replace_prefix(new_subject, new_enclosing <> ".", "")
        {:ok, %{entry | replacement: current_module <> relative}}

      true ->
        {:error, {:nested_declaration, entry.path, entry.range}}
    end
  end

  # references to descendants also name the module, like `Users.Query` when we rename
  # `MyApp.Users`, so we cut them down to that part
  defp module_part(%Entry{} = entry, old_name) do
    descendant_segments =
      length(String.split(entry.subject, ".")) - length(String.split(old_name, "."))

    segments = entry.range |> range_text() |> String.split(".") |> Enum.drop(-descendant_segments)

    if segments == [] do
      []
    else
      module_part = Enum.join(segments, ".")
      end_character = entry.range.start.character + String.length(module_part)
      entry = put_in(entry.range.end.character, end_character)
      [%{entry | edit_range: entry.range}]
    end
  end

  defp adjust_range_for_exacts(
         entries,
         analyses,
         module,
         to_be_renamed,
         replacement,
         new_name,
         target_name
       ) do
    old_suffix_length = String.length(to_be_renamed)
    old_name = Formats.module(module)
    old_leaf = old_name |> String.split(".") |> List.last()
    new_leaf = new_name |> String.split(".") |> List.last()

    Enum.flat_map(entries, fn %Entry{} = entry ->
      source = range_text(entry.range)

      # the new name is typed relative to the enclosing module, like the declaration
      # and the references through its alias
      relative? = entry.subtype == :definition or nested_alias_reference?(analyses, entry)
      whole_name = if relative?, do: new_name, else: target_name

      cond do
        source == old_leaf ->
          entry_replacement =
            if source == old_name or relative?, do: new_name, else: new_leaf

          [%{entry | replacement: entry_replacement}]

        source == to_be_renamed ->
          [%{entry | replacement: whole_name}]

        String.ends_with?(source, ".#{to_be_renamed}") ->
          start_character = entry.edit_range.end.character - old_suffix_length
          entry = put_in(entry.edit_range.start.character, start_character)
          [%{entry | replacement: replacement}]

        String.contains?(source, ".") ->
          [%{entry | replacement: whole_name}]

        true ->
          []
      end
    end)
  end

  defp range_text(range) do
    line(text: text) = range.end.context_line
    String.slice(text, range.start.character - 1, range.end.character - range.start.character)
  end

  defp to_document_changes(analysis, entries, old_name, target_name, rename_files?) do
    %Analysis{document: document} = analysis

    with {:ok, rename_file} <- maybe_rename_file(analysis, entries, rename_files?) do
      entries = Enum.reject(entries, &explicit_alias_reference?(document, analysis, &1))

      {grouped_edits, entries} =
        grouped_alias_edits(analysis, entries, old_name, target_name)

      edits =
        entries
        |> Enum.map(&Edit.new(&1.replacement, &1.edit_range))
        |> Enum.concat(grouped_edits)
        |> Enum.sort_by(&{&1.range.start.line, &1.range.start.character}, :desc)

      changes = Document.Changes.new(document, edits, Rename.Function.client_version(document))
      {:ok, %Document.Changes{changes | rename_file: rename_file}}
    end
  end

  defp grouped_alias_edits(%Analysis{} = analysis, entries, old_name, target_name) do
    {aliases, entries} =
      Enum.reduce(entries, {%{}, []}, fn entry, {aliases, entries} ->
        case grouped_alias_edit(analysis, entry, old_name, target_name) do
          {:ok, alias_ast, edit} ->
            {Map.put(aliases, alias_ast, edit), entries}

          :error ->
            {aliases, [entry | entries]}
        end
      end)

    {Map.values(aliases), Enum.reverse(entries)}
  end

  defp grouped_alias_edit(
         analysis,
         %Entry{subtype: :reference} = entry,
         old_name,
         target_name
       ),
       do: Aliases.rename_grouped(analysis, entry.range.start, old_name, target_name)

  defp grouped_alias_edit(_analysis, _entry, _old_name, _target_name), do: :error

  defp explicit_alias_reference?(document, analysis, %Entry{subtype: :reference} = entry) do
    source = range_text(entry.range)

    case {alias_target?(document, entry), Analysis.scopes_at(analysis, entry.range.start)} do
      {true, _scopes} ->
        false

      {false, [%Scope{} = scope | _]} ->
        scope
        |> Scope.alias_map(entry.range.start)
        |> Enum.any?(fn
          {as, %Analysis.Alias{explicit_as?: true} = alias} ->
            alias_name(as) == source and
              Formats.module(Analysis.Alias.to_module(alias)) == entry.subject

          _alias ->
            false
        end)

      {false, []} ->
        false
    end
  end

  defp explicit_alias_reference?(_document, _analysis, _entry), do: false

  # `defmodule Admin.Filter` inside `MyApp.Users` aliases `Admin` to `MyApp.Users.Admin`
  defp nested_alias_reference?(analyses, %Entry{} = entry) do
    analysis = Map.fetch!(analyses, Document.Path.ensure_uri(entry.path))
    [first_segment | _] = entry.range |> range_text() |> String.split(".")

    case Analysis.scopes_at(analysis, entry.range.start) do
      [%Scope{} = scope | _] ->
        scope
        |> Scope.alias_map(entry.range.start)
        |> Enum.any?(fn {as, alias} ->
          not alias.explicit? and alias_name(as) == first_segment
        end)

      [] ->
        false
    end
  end

  defp alias_target?(document, entry) do
    with {:ok, path} <- Ast.path_at(document, entry.range.start),
         {:alias, _, [target | _options]} <- Enum.find(path, &match?({:alias, _, _}, &1)),
         {:ok, target_range} <- Ast.Range.fetch(target, document) do
      Range.contains?(target_range, entry.range.start)
    else
      _ -> false
    end
  end

  defp alias_name(as), do: Enum.map_join(as, ".", &Atom.to_string/1)
end
