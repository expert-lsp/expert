defmodule Expert.Search.Indexer.ETF do
  @moduledoc """
  Decodes external terms without creating atoms.
  """

  # ETF tags(see https://www.erlang.org/doc/apps/erts/erl_ext_dist.html)
  @version 131
  @compressed 80
  @small_integer_ext 97
  @integer_ext 98
  @new_float_ext 70
  @atom_ext 100
  @small_atom_ext 115
  @atom_utf8_ext 118
  @small_atom_utf8_ext 119
  @small_tuple_ext 104
  @large_tuple_ext 105
  @nil_ext 106
  @string_ext 107
  @list_ext 108
  @binary_ext 109
  @bit_binary_ext 77
  @small_big_ext 110
  @large_big_ext 111
  @export_ext 113
  @map_ext 116
  @new_pid_ext 88

  @doc """
  Decodes a term, with each atom as the result of calling `atom` with its name.
  """
  @spec decode(binary(), (String.t() -> term())) :: {:ok, term()} | :error
  def decode(binary, atom \\ &Function.identity/1)

  def decode(<<@version, @compressed, _size::32, compressed::binary>>, atom) do
    decode(<<@version, :zlib.uncompress(compressed)::binary>>, atom)
  rescue
    ErlangError -> :error
  end

  def decode(<<@version, encoded::binary>>, atom) do
    case term(encoded, atom) do
      {term, <<>>} -> {:ok, term}
      _rest -> :error
    end
  rescue
    FunctionClauseError -> :error
    MatchError -> :error
  end

  def decode(_binary, _atom), do: :error

  @spec decode_debug_info(binary()) :: {:ok, map()} | :error
  def decode_debug_info(<<@version, @compressed, _size::32, compressed::binary>>) do
    debug_info(:zlib.uncompress(compressed))
  rescue
    ErlangError -> :error
  end

  def decode_debug_info(<<@version, encoded::binary>>), do: debug_info(encoded)
  def decode_debug_info(_binary), do: :error

  defp debug_info(<<@small_tuple_ext, 3, encoded::binary>>) do
    with {"debug_info_v1", rest} <- term(encoded),
         {"elixir_erl", <<@small_tuple_ext, 3, rest::binary>>} <- term(rest),
         {"elixir_v1", <<@map_ext, size::32, rest::binary>>} <- term(rest) do
      {:ok, metadata(size, rest, %{})}
    else
      _other -> :error
    end
  rescue
    FunctionClauseError -> :error
    MatchError -> :error
  end

  defp debug_info(_encoded), do: :error

  @spec decode_clauses(binary()) :: [tuple()]
  def decode_clauses(encoded) do
    {clauses, <<>>} = term(encoded)
    clauses
  end

  defp metadata(0, _specs, metadata), do: metadata

  defp metadata(count, encoded, metadata) do
    case term(encoded) do
      # Signatures can take megabytes and we never read them.
      {"signatures", rest} ->
        metadata(count - 1, skip(rest, 1), metadata)

      {"definitions", rest} ->
        {definitions, rest} = definitions(rest)
        metadata(count - 1, rest, Map.put(metadata, "definitions", definitions))

      {key, rest} ->
        {value, rest} = term(rest)
        metadata(count - 1, rest, Map.put(metadata, key, value))
    end
  end

  defp definitions(<<@nil_ext, rest::binary>>), do: {[], rest}

  defp definitions(<<@list_ext, length::32, rest::binary>>) do
    {definitions, <<@nil_ext, rest::binary>>} = definitions(length, rest, [])
    {definitions, rest}
  end

  defp definitions(0, rest, definitions), do: {Enum.reverse(definitions), rest}

  defp definitions(count, <<@small_tuple_ext, 4, rest::binary>>, definitions) do
    # Clauses are about 90% of the debug info and we read few of them, so they stay encoded.
    {[name, kind, meta], clauses} = terms(3, rest, &Function.identity/1, [])
    rest = skip(clauses, 1)
    clauses = binary_part(clauses, 0, byte_size(clauses) - byte_size(rest))
    definitions(count - 1, rest, [{name, kind, meta, clauses} | definitions])
  end

  defp term(encoded), do: term(encoded, &Function.identity/1)

  defp term(<<@small_integer_ext, integer, rest::binary>>, _atom), do: {integer, rest}
  defp term(<<@integer_ext, integer::32-signed, rest::binary>>, _atom), do: {integer, rest}
  defp term(<<@new_float_ext, float::float-64, rest::binary>>, _atom), do: {float, rest}

  defp term(<<@atom_ext, size::16, name::binary-size(size), rest::binary>>, atom),
    do: {atom(name, :latin1, atom), rest}

  defp term(<<@small_atom_ext, size, name::binary-size(size), rest::binary>>, atom),
    do: {atom(name, :latin1, atom), rest}

  defp term(<<@atom_utf8_ext, size::16, name::binary-size(size), rest::binary>>, atom),
    do: {atom(name, :utf8, atom), rest}

  defp term(<<@small_atom_utf8_ext, size, name::binary-size(size), rest::binary>>, atom),
    do: {atom(name, :utf8, atom), rest}

  defp term(<<@small_tuple_ext, arity, rest::binary>>, atom), do: tuple(arity, rest, atom)
  defp term(<<@large_tuple_ext, arity::32, rest::binary>>, atom), do: tuple(arity, rest, atom)
  defp term(<<@nil_ext, rest::binary>>, _atom), do: {[], rest}

  defp term(<<@string_ext, size::16, characters::binary-size(size), rest::binary>>, _atom),
    do: {:binary.bin_to_list(characters), rest}

  defp term(<<@list_ext, length::32, rest::binary>>, atom) do
    {elements, rest} = terms(length, rest, atom, [])
    {tail, rest} = term(rest, atom)
    {Enum.reduce(Enum.reverse(elements), tail, &[&1 | &2]), rest}
  end

  defp term(<<@binary_ext, size::32, binary::binary-size(size), rest::binary>>, _atom),
    do: {binary, rest}

  defp term(<<@bit_binary_ext, size::32, bits, data::binary-size(size), rest::binary>>, _atom) do
    prefix_size = size - 1
    <<prefix::binary-size(^prefix_size), last>> = data
    {<<prefix::binary, Bitwise.bsr(last, 8 - bits)::size(bits)>>, rest}
  end

  defp term(<<@small_big_ext, size, sign, digits::binary-size(size), rest::binary>>, _atom),
    do: {big(digits, sign), rest}

  defp term(<<@large_big_ext, size::32, sign, digits::binary-size(size), rest::binary>>, _atom),
    do: {big(digits, sign), rest}

  # Building the fun would create its module's and function's atoms.
  defp term(<<@export_ext, rest::binary>>, atom) do
    {[module, function, arity], rest} = terms(3, rest, atom, [])
    {{:fun, module, function, arity}, rest}
  end

  # Building the pid would create its node's atom.
  defp term(<<@new_pid_ext, rest::binary>>, atom) do
    {node, <<id::32, serial::32, creation::32, rest::binary>>} = term(rest, atom)
    {{:pid, node, id, serial, creation}, rest}
  end

  defp term(<<@map_ext, size::32, rest::binary>>, atom) do
    {pairs, rest} = terms(size * 2, rest, atom, [])
    {pairs |> Enum.chunk_every(2) |> Map.new(fn [key, value] -> {key, value} end), rest}
  end

  defp tuple(arity, rest, atom) do
    {elements, rest} = terms(arity, rest, atom, [])
    {List.to_tuple(elements), rest}
  end

  defp terms(0, rest, _atom, elements), do: {Enum.reverse(elements), rest}

  defp terms(count, rest, atom, elements) do
    {element, rest} = term(rest, atom)
    terms(count - 1, rest, atom, [element | elements])
  end

  # Skips `count` terms and returns the rest of the binary. Terms don't store
  # their size, so we match each tag to know how many bytes or elements follow it.
  # The zero clause is last so the VM reuses one match context for the whole binary.
  defp skip(<<@small_integer_ext, _, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@integer_ext, _::32, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@new_float_ext, _::64, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@atom_ext, size::16, _::binary-size(size), rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@small_atom_ext, size, _::binary-size(size), rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@atom_utf8_ext, size::16, _::binary-size(size), rest::binary>>, count)
       when count > 0, do: skip(rest, count - 1)

  defp skip(<<@small_atom_utf8_ext, size, _::binary-size(size), rest::binary>>, count)
       when count > 0, do: skip(rest, count - 1)

  defp skip(<<@small_tuple_ext, arity, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1 + arity)

  defp skip(<<@large_tuple_ext, arity::32, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1 + arity)

  defp skip(<<@nil_ext, rest::binary>>, count) when count > 0, do: skip(rest, count - 1)

  defp skip(<<@string_ext, size::16, _::binary-size(size), rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@list_ext, length::32, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1 + length + 1)

  defp skip(<<@binary_ext, size::32, _::binary-size(size), rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1)

  defp skip(<<@bit_binary_ext, size::32, _bits, _::binary-size(size), rest::binary>>, count)
       when count > 0, do: skip(rest, count - 1)

  defp skip(<<@small_big_ext, size, _sign, _::binary-size(size), rest::binary>>, count)
       when count > 0, do: skip(rest, count - 1)

  defp skip(<<@large_big_ext, size::32, _sign, _::binary-size(size), rest::binary>>, count)
       when count > 0, do: skip(rest, count - 1)

  defp skip(<<@export_ext, rest::binary>>, count) when count > 0, do: skip(rest, count - 1 + 3)

  defp skip(<<@map_ext, size::32, rest::binary>>, count) when count > 0,
    do: skip(rest, count - 1 + size * 2)

  defp skip(<<@new_pid_ext, rest::binary>>, count) when count > 0 do
    <<_id::32, _serial::32, _creation::32, rest::binary>> = skip(rest, 1)
    skip(rest, count - 1)
  end

  defp skip(rest, 0), do: rest

  defp big(digits, 0), do: :binary.decode_unsigned(digits, :little)
  defp big(digits, 1), do: -:binary.decode_unsigned(digits, :little)

  defp atom("nil", _encoding, _atom), do: nil
  defp atom("true", _encoding, _atom), do: true
  defp atom("false", _encoding, _atom), do: false
  defp atom(name, :utf8, atom), do: atom.(name)
  defp atom(name, :latin1, atom), do: name |> :unicode.characters_to_binary(:latin1) |> atom.()
end
