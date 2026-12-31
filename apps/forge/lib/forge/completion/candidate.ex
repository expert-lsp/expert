defmodule Forge.Completion.Candidate do
  @doc """
  Returns whether a name starts with the first character of the hint and has the rest in order.

      iex> Forge.Completion.Candidate.matches?("get_state", "gs")
      true

      iex> Forge.Completion.Candidate.matches?("get_state", "st")
      false
  """
  def matches?(_name, ""), do: true

  def matches?(<<char::utf8, name::binary>>, <<char::utf8, hint::binary>>),
    do: ordered?(name, hint)

  def matches?(_name, _hint), do: false

  @doc """
  Returns whether a function matches the hint. In `map/`, the hint is the complete name.
  """
  def matches?(name, arity, hint) do
    if String.ends_with?(hint, "/"),
      do: String.starts_with?("#{name}/#{arity}", hint),
      else: matches?(name, hint)
  end

  defp ordered?(_name, ""), do: true
  defp ordered?("", _hint), do: false

  defp ordered?(<<char::utf8, name::binary>>, <<char::utf8, hint::binary>>),
    do: ordered?(name, hint)

  defp ordered?(<<_char::utf8, name::binary>>, hint), do: ordered?(name, hint)

  defmodule Function do
    @moduledoc false
    defstruct [
      :argument_names,
      :arity,
      :name,
      :origin,
      :type,
      :visibility,
      :spec,
      :summary,
      :metadata,
      parens?: true
    ]
  end

  defmodule Callback do
    @moduledoc false
    defstruct [
      :argument_names,
      :arity,
      :name,
      :origin,
      :type,
      :spec,
      :summary,
      :metadata,
      parens?: true
    ]
  end

  defmodule Macro do
    @moduledoc false
    defstruct [
      :argument_names,
      :arity,
      :name,
      :origin,
      :type,
      :visibility,
      :spec,
      :summary,
      :metadata,
      parens?: true
    ]
  end

  defmodule Macrocallback do
    @moduledoc false
    defstruct [
      :argument_names,
      :arity,
      :name,
      :origin,
      :type,
      :spec,
      :summary,
      :metadata,
      parens?: true
    ]
  end

  defmodule Typespec do
    @moduledoc false
    defstruct [
      :argument_names,
      :arity,
      :doc,
      :metadata,
      :type,
      :name,
      :origin,
      :signature,
      :spec,
      parens?: true
    ]
  end

  defmodule Module do
    @moduledoc false
    defstruct [:full_name, :metadata, :name]
  end

  defmodule Behaviour do
    @moduledoc false
    defstruct [:full_name, :metadata, :name]
  end

  defmodule Protocol do
    @moduledoc false
    defstruct [:full_name, :metadata, :name]
  end

  defmodule Struct do
    @moduledoc false
    defstruct [:full_name, :metadata, :name]
  end

  defmodule StructField do
    @moduledoc false
    defstruct [:call?, :name, :origin, :type_spec]

    def new(name, origin) do
      %__MODULE__{name: name, origin: origin, call?: false}
    end
  end

  defmodule MapField do
    @moduledoc false
    defstruct [:call?, :name, :type]
  end

  defmodule ModuleAttribute do
    @moduledoc false
    defstruct [:name]
  end

  defmodule Variable do
    @moduledoc false
    defstruct [:name, :type, key?: false, rejected?: false]
  end

  defmodule Snippet do
    @moduledoc false
    defstruct [:detail, :documentation, :filter_text, :kind, :label, :priority, :snippet]
  end

  defmodule Generic do
    @moduledoc false

    @kinds [
      :class,
      :color,
      :constant,
      :constructor,
      :enum,
      :enum_member,
      :event,
      :field,
      :file,
      :folder,
      :function,
      :interface,
      :keyword,
      :method,
      :module,
      :operator,
      :property,
      :reference,
      :snippet,
      :struct,
      :text,
      :type_parameter,
      :unit,
      :value,
      :variable
    ]

    defstruct [
      :detail,
      :documentation,
      :filter_text,
      :insert_text,
      :kind,
      :label,
      :range,
      :snippet
    ]

    def kinds, do: @kinds
  end

  defmodule BitstringOption do
    defstruct [:name, :type]
  end
end
