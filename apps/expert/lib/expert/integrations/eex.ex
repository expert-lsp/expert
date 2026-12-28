defmodule Expert.Integrations.EEx do
  @moduledoc false

  alias Forge.Ast
  alias Forge.Ast.Heex

  @language_ids ["eex", "eelixir", "html-eex"]

  def document do
    %{
      contexts: Enum.map(@language_ids, &%{language_id: &1, scope: :eex}),
      scopes: %{
        eex: %{
          entries: [],
          handlers: [
            {"completion", {__MODULE__, :complete}},
            {"resolve", {__MODULE__, :resolve}}
          ]
        }
      }
    }
  end

  def complete(request) do
    with nil <- delegate(request), do: %{mode: :override, items: [], incomplete?: false}
  end

  def resolve(request), do: delegate(request)

  defp delegate(%{source: source, position: position}) do
    with {:ok, events} <- scan(source),
         {masked, spans} = mask(source, events),
         true <- Enum.any?(spans, &within?(position, &1)) do
      %{delegate: %{source: masked}}
    else
      _ -> nil
    end
  end

  # EEx rejects tags left unclosed while typing, as in `<%= foo`, so we retry with the tag closed.
  defp scan(source) do
    with :error <- Heex.scan(source), do: Heex.scan(source <> "%>")
  end

  defp mask(source, events) do
    lines =
      for {line, index} <- source |> String.split("\n") |> Enum.with_index(1),
          into: %{},
          do: {index, String.duplicate(" ", columns(line))}

    {spans, lines} =
      for {type, code, start} <- events, type != :interpolation, reduce: {[], lines} do
        {spans, lines} ->
          code = drop_closing_comment(code)
          {lines, stop} = write(lines, start, code)
          # tags on one line, as in `<%= a %><%= b %>`, stay separate expressions
          {lines, _after} = write(lines, stop, if(String.trim(code) == "", do: "", else: ";"))
          {[{start, stop} | spans], lines}
      end

    {Enum.map_join(1..map_size(lines)//1, "\n", &lines[&1]), spans}
  end

  # comments that end a tag would hide the tags after them on the line, as in
  # `<% # note %><%= a %>`
  defp drop_closing_comment(code) do
    [last | earlier] = code |> String.split("\n") |> Enum.reverse()

    with true <- String.contains?(last, "#"),
         %{column: column} <- Enum.find(comments(code), &(&1.line == length(earlier) + 1)) do
      {before, _comment} = split_at(last, column - 1)
      Enum.join(Enum.reverse([before | earlier]), "\n")
    else
      _ -> code
    end
  end

  defp comments(code) do
    case Ast.from(code) do
      {:ok, _ast, comments} -> comments
      {:error, :crashed, _exception, _stacktrace} -> []
      {:error, _ast, _error, comments} -> comments
      {:error, _error} -> []
    end
  end

  defp write(lines, {line, column}, text) do
    for {segment, index} <- text |> String.split("\n") |> Enum.with_index(),
        reduce: {lines, {line, column}} do
      {lines, _position} ->
        line = line + index
        column = if index == 0, do: column, else: 1

        {Map.update!(lines, line, &overwrite(&1, column, segment)),
         {line, column + columns(segment)}}
    end
  end

  defp overwrite(line, column, segment) do
    {before, rest} = split_at(line, column - 1)
    {_replaced, rest} = split_at(rest, columns(segment))
    before <> segment <> rest
  end

  defp columns(text), do: text |> String.to_charlist() |> length()

  defp split_at(text, count) do
    {before, rest} = text |> String.to_charlist() |> Enum.split(count)
    {List.to_string(before), List.to_string(rest)}
  end

  defp within?(%{line: line, character: character}, {start, stop}),
    do: {line, character} >= start and {line, character} <= stop
end
