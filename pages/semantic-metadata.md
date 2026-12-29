# Semantic metadata

> [!WARNING]
> This feature is experimental and may have breaking changes in any release.

Functions and macros often accept arguments that follow rules the compiler
doesn't check: the keys of an options list, the functions available inside a
query, the values of a field type. Semantic metadata describes these rules as
data stored in compiled modules. Tools read it from BEAM files to understand
the code that calls those functions and macros. Editors, for example, can show
the documentation of an option, find the function that a name refers to, or
complete the values of a key.

This document specifies version 1 of the semantic metadata format.

## Conventions

The key words "MUST", "MUST NOT", "REQUIRED", "SHOULD", "SHOULD NOT",
"RECOMMENDED", "MAY", and "OPTIONAL" in this document are to be interpreted as
described in [BCP 14](https://www.rfc-editor.org/info/bcp14) when, and only
when, they appear in all capitals.

A field that is not marked as REQUIRED is OPTIONAL. Maps defined by this
specification MUST NOT contain fields other than the ones listed for them.

A document that does not conform to this specification is invalid. The effect
of an invalid document is unspecified.

## Storage

Semantic metadata is stored in the `:elixir_semantic_metadata` module
attribute. The attribute MUST be registered with `accumulate: true` and
`persist: true`, so that a module can hold several values and the values are
written into the BEAM file.

Each value of the attribute is a tuple `{:elixir_semantic_metadata_v1,
document}`, where `document` is a [document](#document). Each assignment of
the attribute adds one document. Unrelated rules SHOULD be in separate
documents.

```elixir
defmodule My.Query do
  Module.register_attribute(__MODULE__, :elixir_semantic_metadata,
    accumulate: true,
    persist: true
  )

  @elixir_semantic_metadata {
    :elixir_semantic_metadata_v1,
    %{
      contexts: [
        %{mfa: {My.Query, :from, 2}, argument: 1, scope: :query_options}
      ],
      scopes: %{
        query_options: %{
          entries: [
            %{
              kind: :keyword,
              name: :where,
              doc: "Filters the query.",
              value_scope: :expressions
            },
            %{kind: :keyword, name: :limit, doc: "Sets the maximum result count."}
          ]
        },
        expressions: %{
          entries: [
            %{
              kind: :function,
              mfa: {My.Query.API, :coalesce, 2},
              doc: {My.Query.API, :function, :coalesce, 2}
            },
            %{kind: :literal, value: true},
            %{kind: :literal, value: false}
          ]
        }
      }
    }
  }
end
```

This document describes the second argument of `My.Query.from/2`, as in
`My.Query.from(User, where: active, limit: 10)`. The argument is a keyword
list with the keys `where:` and `limit:`. The value of `where:` is an
expression that can use `My.Query.API.coalesce/2`, `true`, and `false`.

### Documents in macros

The attribute MAY be set inside `quote`, which adds the document to the module
that calls the macro. There, `__MODULE__` is the calling module, so the
document can name the functions that the macro defines:

```elixir
defmodule My.Worker do
  defmacro __using__(_options) do
    quote do
      Module.register_attribute(__MODULE__, :elixir_semantic_metadata,
        accumulate: true,
        persist: true
      )

      @elixir_semantic_metadata {
        :elixir_semantic_metadata_v1,
        %{
          contexts: [%{mfa: {__MODULE__, :new, 2}, argument: 1, scope: :options}],
          scopes: %{
            options: %{
              entries: [
                %{kind: :keyword, name: :queue},
                %{kind: :keyword, name: :priority}
              ]
            }
          }
        }
      }

      def new(arguments, options), do: {arguments, options}
    end
  end
end

defmodule MyApp.EmailWorker do
  use My.Worker
end
```

This document describes the second argument of `MyApp.EmailWorker.new/2`, with
the keys `queue:` and `priority:`.

## Document

A document is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:contexts` | list of [contexts](#contexts) | REQUIRED. The positions where the document applies. MUST NOT be empty. |
| `:scopes` | map of scope name to [scope](#scope) | REQUIRED. The scopes of the document. |
| `:data` | keyword list | Data for tools, about the whole document. See [Data](#data). |

Every scope name in a context or in a `:value_scope` MUST be a key of
`:scopes`.

## Contexts

A context selects a scope at the positions it matches. There are four kinds of
contexts: function argument, function block, language, and sigil contexts.

Contexts can be nested, as in a sigil inside the argument of a call. The
innermost call or sigil with a context selects the scope. Here, `active` is in
the context of the argument, and `a = 1` in the context of the sigil:

```elixir
My.Query.from(User, where: active)
My.Query.from(User, where: ~SQL"a = 1")
```

The contexts of a document MUST be unique: no two contexts in `:contexts` have
the same function argument, function block, language ID, or sigil.

### Several documents

Several documents MAY have the same context, and all of them apply. A library
can describe functions of another library, and a project can add its own macros
to the ones that a library describes. With this document and the one in
[Storage](#storage), the value of `where:` can use `coalesce/2`, `true`,
`false`, and `MyApp.QueryMacros.published_since/1`:

```elixir
%{
  contexts: [
    %{mfa: {My.Query, :from, 2}, argument: 1, scope: :query_options}
  ],
  scopes: %{
    query_options: %{
      entries: [%{kind: :keyword, name: :where, value_scope: :macros}]
    },
    macros: %{
      entries: [%{kind: :macro, mfa: {MyApp.QueryMacros, :published_since, 1}}]
    }
  }
}
```

Scope names belong to their document, so the two `:query_options` scopes are
different scopes. An entry that is in several documents, such as `:where` above,
counts as one entry. Its documentation is the first `:doc` in document order,
and the value scopes of all of them apply to its value.

In the contexts of a call, the documents of the module that defines the function
come first. The other documents are in the order of the names of their modules.

### Function argument context

| Field | Type | Description |
|---|---|---|
| `:mfa` | `{module, atom, arity}` | REQUIRED. The function or macro. The arity is an integer from `0` to `255`. |
| `:argument` | non-negative integer | REQUIRED. The zero-based position of the argument. |
| `:scope` | scope name | REQUIRED. The scope selected in the argument. |

This context selects `:query_options` in the second argument of
`My.Query.from/2`:

```elixir
%{mfa: {My.Query, :from, 2}, argument: 1, scope: :query_options}
```

A call matches the context when it calls the function of `:mfa` with as many
arguments as the arity. In a pipe, the piped value is the first argument. A
`do` block is the last argument. Both calls below are calls to `where/3` with
`user.active` as argument `2`:

```elixir
where(query, [user], user.active)
query |> where([user], user.active)
```

The call can be:

- a remote call, such as `My.Query.from(...)`, or `Q.from(...)` after
  `alias My.Query, as: Q`
- a local call to a function of the current module, or to a function imported
  at the call, including imports added by macros such as `use`
- a local call to a call entry of the scope selected by an outer call. In
  `My.Query.from(User, where: coalesce(name, |))`, `coalesce(name, |)` matches
  a context for `My.Query.API.coalesce/2`, because `coalesce/2` is an entry of
  the `:expressions` scope.

Each arity of a function with default arguments requires its own context. For
`field(name, type \\ :string, opts \\ [])`, the type is argument `1` of both
`field/2` and `field/3`, as in `field :name, :string` and
`field :name, :string, default: ""`.

### Function block context

| Field | Type | Description |
|---|---|---|
| `:mfa` | `{module, atom, arity}` | REQUIRED. The function or macro. |
| `:block` | `:do`, `:else`, `:after`, `:rescue`, or `:catch` | REQUIRED. The block. |
| `:scope` | scope name | REQUIRED. The scope selected in the block. |

Calls match as in [function argument contexts](#function-argument-context).
These contexts select `:body` in the `do` block of `My.DSL.run/1`, and
`:fallback` in its `else` block:

```elixir
%{mfa: {My.DSL, :run, 1}, block: :do, scope: :body}
%{mfa: {My.DSL, :run, 1}, block: :else, scope: :fallback}
```

### Language context

| Field | Type | Description |
|---|---|---|
| `:language_id` | string | REQUIRED. The language ID of the documents. |
| `:scope` | scope name | REQUIRED. The scope selected in those documents. |

This context selects `:template` in `my-template` documents:

```elixir
%{language_id: "my-template", scope: :template}
```

In documents of other languages, the scope applies everywhere. In Elixir
documents, it applies to all the code, including the arguments and blocks of
calls that have their own contexts. There, both scopes apply, and the entries and
handlers of the call come first. It does not apply to the text of a sigil that
has a context.

### Sigil context

| Field | Type | Description |
|---|---|---|
| `:sigil` | string | REQUIRED. The name of the sigil, without `~`. |
| `:scope` | scope name | REQUIRED. The scope selected between the delimiters of the sigil, outside of its interpolations. |

The name is one lowercase letter, or one uppercase letter followed by any
number of uppercase letters and digits, as in `"q"` or `"SQL"`. Sigil contexts
match by name, so this context selects `:sql` inside every `~SQL` sigil,
whichever module defines it:

```elixir
%{sigil: "SQL", scope: :sql}
```

## Scope

A scope describes what can be written at the positions its contexts select.
A scope name is an integer, a string, or an atom other than `nil`. Several
contexts MAY select the same scope.

| Field | Type | Description |
|---|---|---|
| `:entries` | list of [entries](#entries) | REQUIRED. The entries of the scope. MAY be empty. |
| `:data` | keyword list | Data for tools. See [Data](#data). |

## Entries

An entry is one of the things that can be written in a scope: a function, a
keyword key, or a literal value. Every entry has these fields:

| Field | Type | Description |
|---|---|---|
| `:kind` | atom | REQUIRED. The kind of the entry. |
| `:doc` | string or `{module, kind, atom, arity}` | The documentation of the entry. |

A `:doc` string is Markdown. A `:doc` tuple refers to the documentation of a
function or a macro, where `kind` is `:function` or `:macro`. In the example
of [Storage](#storage), the `coalesce/2` entry has the `@doc` of
`My.Query.API.coalesce/2`:

```elixir
defmodule My.Query.API do
  @doc """
  Returns `left` when it is not `nil`. Otherwise returns `right`.
  """
  def coalesce(left, right), do: if(is_nil(left), do: right, else: left)
end
```

The entries of a scope MUST be unique: no two entries of a scope have the same
`:kind` and the same `:mfa`, `:name`, or `:value`.

### Call entry

A call entry is a definition with a name and an arity, such as a function or a
macro. Its `:kind` is any atom other than `:keyword` and `:literal`. These
kinds have a defined meaning, and any other kind is defined by the library:

| Kind | Entry |
|---|---|
| `:function` | A function. |
| `:macro` | A macro. |
| `:callback` | A callback of a behaviour. |
| `:macrocallback` | A macro callback of a behaviour. |
| `:typespec` | A type. |

Call entries have this field:

| Field | Type | Description |
|---|---|---|
| `:mfa` | `{module, atom, arity}` | REQUIRED. The module, the name, and the arity of the definition. |

```elixir
%{kind: :function, mfa: {My.Query.API, :coalesce, 2}}
%{kind: :macro, mfa: {My.DSL, :attribute, 2}}
```

### Keyword entry

A keyword entry is a key of a keyword list. Its `:kind` is `:keyword`.

| Field | Type | Description |
|---|---|---|
| `:name` | atom | REQUIRED. The key. |
| `:value_scope` | scope name | The scope of the value of the key. |

```elixir
%{kind: :keyword, name: :mode, value_scope: :modes}
```

In the example of [Storage](#storage), `:where` has the value scope
`:expressions`, so the value of `where:` is in the `:expressions` scope. In
nested keyword lists, each value has the scope of its key. The value of a key
without a `:value_scope`, or of a key without an entry in the scope, has no
scope.

The `:value_scope` references of a document MAY form cycles: the value scope
of a key MAY be the scope that holds the key, or a scope whose own keys lead
back to it. This describes recursive options, such as a `:filters` option
whose value accepts another `:filters` option.

### Literal entry

A literal entry is a value written as it is. Its `:kind` is `:literal`.

| Field | Type | Description |
|---|---|---|
| `:value` | atom, string, number, boolean, or `nil` | REQUIRED. The value. |

```elixir
%{kind: :literal, value: :open}
%{kind: :literal, value: "automatic"}
%{kind: :literal, value: 10}
%{kind: :literal, value: nil}
```

## Data

The `:data` field of a document or a scope is a keyword list keyed by tool
name. Each tool defines the form of its own value. A key MAY appear more than
once, and every occurrence applies.

```elixir
%{
  entries: [],
  data: [
    expert: %{facets: %{hover: [{My.Query.Expert, :hover, 1}]}},
    another_tool: %{feature: :example}
  ]
}
```

Values MUST be plain terms: atoms, strings, numbers, booleans, `nil`, lists,
tuples, and maps other than structs.

This document specifies the value of the `:expert` key. See
[Expert handlers](#expert-handlers).

## Expert handlers

Entries list what is known when a library compiles. Part of what can be written
in a scope is only known in the project that uses the library. In this call,
`name` is a field of `MyApp.User`, a schema that the authors of `My.Query` have
never seen:

```elixir
My.Query.from(MyApp.User, where: name)
```

For these cases, a library can give
[Expert](https://github.com/expert-lsp/expert) functions to call while the user
edits. These functions are called handlers. They receive the code around the
cursor, run inside the user's project, and can read `MyApp.User` to find its
fields.

### Writing a handler

This handler shows the type of a field when the user hovers it:

```elixir
defmodule My.Query.Expert do
  def hover(%{identifier: identifier, call: %{args: [source | _]}, aliases: aliases}) do
    schema = schema(source, aliases)
    field = Enum.find(fields(schema), &(Atom.to_string(&1) == identifier))

    if field, do: "Field of type `#{inspect(schema.__schema__(:type, field))}`"
  end

  # The source is the code of the first argument, such as `User`, which can be
  # an alias of `MyApp.User`.
  defp schema({:__aliases__, _meta, [first | rest]}, aliases) when is_atom(first),
    do: Module.concat([Map.get(aliases, [first], first) | rest])

  defp schema(_source, _aliases), do: nil

  defp fields(schema) do
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__schema__, 1),
      do: schema.__schema__(:fields),
      else: []
  end
end
```

The handler is added to the `:expert` data of the scope where it applies. Fields
are written in the value of `where:`, so this one goes in the `:expressions`
scope:

```elixir
expressions: %{
  entries: [%{kind: :function, mfa: {My.Query.API, :coalesce, 2}}],
  data: [expert: %{facets: %{hover: [{My.Query.Expert, :hover, 1}]}}]
}
```

Hovering `name` in the call above now shows "Field of type `:string`".

Handlers are plain functions that take a map and return plain data, so the
library needs no dependency on Expert.

### Facets

Each editor feature that handlers can extend is a facet. The value of the
`:expert` key lists the handlers of each facet:

| Field | Type | Description |
|---|---|---|
| `:facets` | map of facet to list of `{module, atom, 1}` | The handlers of each facet, as the module and the name of functions with one argument. |

| Facet | What its handlers provide | In the data of |
|---|---|---|
| [`:completion`](#completion) | Completions that aren't entries, such as the fields of a schema. | scope |
| [`:hover`](#hover) | Documentation for the code under the cursor. | scope |
| [`:definition`](#definition) | The places that go to definition opens. | scope |
| [`:resolve`](#resolve) | The module, function, macro, or type that the code under the cursor refers to. | scope |
| [`:signature_help`](#signature-help) | The signatures of the call that the user is writing. | scope |
| [`:references`](#references) | The places in the project that refer to a module, function, macro, or type. | document |

When the code under the cursor stands for an Elixir definition, such as an
`:index` that names a controller function, a `:resolve` handler is enough for
hover, go to definition, find references, and call hierarchy to work on it.
`:hover` and `:definition` handlers are for everything else, such as the field
above.

### When handlers run

Handlers in the data of a scope run when the cursor is in that scope. In
`My.Query.from(MyApp.User, where: name)`, the handlers of `:query_options` run
on `where:`, and the handlers of `:expressions` run on `name`. Inside strings
only `:completion` handlers run, and inside comments none do.

`:references` handlers are in the data of the document because a search for
references starts somewhere else. The user asks for the references of a function
where it is defined, and the handlers find the ones in the calls that the
document describes.

Handlers run with the compiled modules of the project available. Modules that
don't compile yet are missing, so handlers SHOULD check a module with
`Code.ensure_loaded?/1` before calling it, as `fields/1` does above.

A handler has 10 seconds to return. The result of a handler that takes longer,
raises, or returns something other than the result of its facet is ignored.

## Handler reference

Handlers take one argument, the request, and return a result. The sections on
positions, requests, and several handlers apply to every facet. After them, each
facet has its own section with the fields of its request and the result that it
expects.

### Positions and ranges

A position is a map with a `:line` and a `:character`, both starting at 1. The
`:character` counts Unicode codepoints, so `é` is one character and `👍🏽` is two.

A range is a map with a `:start` and an `:end` position. The `:end` is
exclusive. When `My.Query.from(User, where: name)` is the first line of a file,
the range of `name` is:

```elixir
%{start: %{line: 1, character: 28}, end: %{line: 1, character: 32}}
```

### Requests

A request is a map. Every field listed for a request is REQUIRED, and is
`nil` only where its type or its description says so. The requests of all
facets in a scope have these fields:

| Field | Type | Description |
|---|---|---|
| `:aliases` | map of alias segments to module | The aliases at the cursor, including aliases defined by macros before the cursor, such as `%{[:Account] => MyApp.Account}`. |
| `:ancestors` | list of quoted nodes | The nodes around the cursor, from the cursor out to the enclosing module. |
| `:environments` | list of maps | In a language scope, the environments that modules of the project compile the file in, as `EEx.function_from_file/5` and `embed_templates` do: each has the `:module`, the `:function` as `{atom, arity}`, and the `:aliases` and `:imports` at the point of compilation, with the types of this table. Empty when no module compiles the file. Absent in other scopes. |
| `:call` | map | The call whose context selected the scope. `:args` are its arguments, starting with the piped value in a pipe. `:ast` is the call, or the whole pipe. `:target` is the `{module, name, arity}` of the context. For language and sigil contexts, `:args` is `[]`, and `:ast` and `:target` are `nil`. |
| `:imports` | list of `{module, atom, arity}` | The functions and macros imported at the cursor, including imports added by macros before the cursor. |
| `:language_id` | string | The language of the document. |
| `:module` | string or `nil` | The name of the enclosing module, such as `"MyApp.Query"`. |
| `:path` | string | The path of the document. |
| `:uri` | string | The URI of the document. |
| `:position` | position | The cursor. |
| `:semantic` | map | The name of the scope at the cursor as `:scope`, and the `:target` of `:call`. |
| `:sigil` | map or `nil` | For a sigil context, the sigil `:name`, the `:range` of the whole sigil, and the `:content` range between its delimiters. |
| `:source` | string | The text of the document. |

The `:position` and the ranges of a request are in its `:source`, and so are
the ranges of its result. The range of a [location](#definition) is in the
file of its `:path`.

The quoted nodes in `:ancestors` and `:call` are parsed from the source up to
the cursor, which is a `{:__cursor__, meta, []}` node. They have the form that
`Code.Fragment.container_cursor_to_quoted/2` returns with the options
`columns: true`, `token_metadata: true`, `unescape: false`, and a
`:literal_encoder` that wraps each literal in a `{:__block__, meta, [literal]}`
node.

This is the completion request for `My.Query.from(Account, where: na|)` in a
module with `alias MyApp.Account`:

```elixir
%{
  aliases: %{[:Account] => MyApp.Account},
  ancestors: [cursor_ast, ..., call_ast, module_ast],
  call: %{
    args: [{:__aliases__, meta, [:Account]}, options_ast],
    ast: call_ast,
    target: {My.Query, :from, 2}
  },
  context: :code,
  hint: "na",
  imports: [{Kernel, :is_nil, 1}, ...],
  language_id: "elixir",
  module: "MyApp.Query",
  path: "/project/lib/my_app/query.ex",
  position: %{line: 12, character: 41},
  semantic: %{scope: :expressions, target: {My.Query, :from, 2}},
  sigil: nil,
  source: "defmodule MyApp.Query do\n...\nend",
  uri: "file:///project/lib/my_app/query.ex"
}
```

### Several handlers

A scope MAY have several handlers of a facet, in one list or under several
`:expert` keys, and [several documents](#several-documents) can have handlers
for the same position. All of them take the request, in the order of the
documents, then of the keys, and then of each list. Their results combine:

| Facet | Combined result |
|---|---|
| `:completion` | The items of all handlers, in handler order. See [Combining results](#combining-results). |
| `:hover` | The hovers of all handlers, in handler order, followed by the documentation of the entry that the identifier names, and by the Elixir hover. |
| `:definition` | The locations of all handlers, in handler order. |
| `:resolve` | The first result other than `nil`, in handler order. |
| `:references` | The locations of all handlers of all documents. |
| `:signature_help` | The signatures of all handlers, in handler order, followed by the Elixir signatures. The first signature is the active one. |

When the result of a handler is [ignored](#when-handlers-run), the results of
the others still combine.

### Completion

The request has these additional fields:

| Field | Type | Description |
|---|---|---|
| `:context` | `:code` or `:string` | `:string` when the cursor is inside a string. |
| `:hint` | string | The identifier before the cursor, or `""`. After a dot, the name after the dot, such as `"na"` after `user.na`. In a string, the run of letters, digits, and `_ ! ? . / : -` before the cursor, such as `"user.cr"` after `"user.cr`. |

#### Entries as completions

The entries of the scope are completions in code, with their documentation,
under these rules:

- An entry is a completion when its name starts with `:hint`, ignoring case.
  The name is the function name of a call entry, the key of a keyword entry,
  and the value of a literal entry as written, without the colon of an atom.
- Keyword entries whose key is already in the keyword list at the cursor are
  left out. In `My.Query.from(User, limit: 10, |)`, `where:` is a completion
  and `limit:` is left out.
- After a dot, as in `user.na|`, no entry is a completion.

The `:kind` of a [call entry](#call-entry) sets the form of its completion:

| Kind | Completion |
|---|---|
| `:function`, `:macro` | The call, as Elixir completes functions and macros. |
| `:typespec` | The type, as Elixir completes types. |
| `:callback`, `:macrocallback` | The definition of the callback, as Elixir completes callbacks and macro callbacks. |
| any other kind | The call, labeled `name/arity`. Its icon is the one of the kind when the kind is also a [completion item kind](#completion-items), and the one of `:text` otherwise. |

#### Completion items

The result is a list of completion items, which are completions everywhere in
the scope. With this handler in `My.Query.Expert`, the completions in
`My.Query.from(MyApp.User, where: na|)` include `name`:

```elixir
def complete(%{hint: hint, call: %{args: [source | _]}, aliases: aliases}) do
  for field <- fields(schema(source, aliases)),
      name = Atom.to_string(field),
      String.starts_with?(name, hint),
      do: %{label: name, kind: :field, detail: "Schema field"}
end
```

Completion items are maps with these fields:

| Field | Type | Description |
|---|---|---|
| `:label` | string | REQUIRED. The text shown in the list. |
| `:kind` | completion item kind | REQUIRED. The category of the item, which sets its icon. |
| `:insert_text` | string | The text to insert. Defaults to `:label`. |
| `:snippet` | string | A snippet to insert in place of `:insert_text`. An item MUST NOT have both. |
| `:filter_text` | string | The text to filter by. Defaults to `:label`. |
| `:detail` | string | A short description. |
| `:documentation` | string | A longer description, in Markdown. |
| `:range` | range | The text that the item replaces. |

The completion item kinds are the ones of the Language Server Protocol:
`:class`, `:color`, `:constant`, `:constructor`, `:enum`, `:enum_member`,
`:event`, `:field`, `:file`, `:folder`, `:function`, `:interface`, `:keyword`,
`:method`, `:module`, `:operator`, `:property`, `:reference`, `:snippet`,
`:struct`, `:text`, `:type_parameter`, `:unit`, `:value`, and `:variable`.

The `:range` MUST start and end on the same line. A range on the cursor line
that contains the cursor is replaced exactly. Items with any other range, or
without one, replace the identifier before the cursor as Elixir reads it. In
other languages, where Elixir reads a different identifier, the `:range`
SHOULD be the typed text, such as `bu` in `<.bu`.

#### Combining results

The result MAY instead be a map that sets how its items combine with other
completions:

```elixir
%{mode: :override, incomplete?: false, items: [%{label: "name", kind: :field}]}
```

| Field | Type | Description |
|---|---|---|
| `:items` | list of completion items | REQUIRED. The items. |
| `:mode` | `:augment` or `:override` | `:augment` adds the items to the entries of the scope and to the Elixir completions. `:override` makes the items and the entries of the scope the whole result. Defaults to `:augment`. |
| `:incomplete?` | boolean | `true` when the list can change as the user types, `false` when it is final. Defaults to `true`. |

A list `items` is equivalent to `%{items: items}`, with the defaults of
`:mode` and `:incomplete?`.

With the result `%{mode: :override, incomplete?: false, items: []}`, the
completions are the entries of the scope, so a scope without entries has no
completions.

With [several handlers](#several-handlers), the mode is `:override` when any
result has it, and the list is incomplete when any result is. An `:override` from
a handler of a call also leaves out the entries and items of
[language contexts](#language-context).

#### Delegating completion

In a document of another language, the result MAY delegate completion to
Elixir source:

```elixir
%{delegate: %{source: elixir_source}}
```

The result MUST have only the `:delegate` field, and the delegation only the
`:source` field. A map with other fields is not a delegation.

Positions in the source are positions in the document. The source MUST have
the cursor at the same line and character as the document, and the code that
a completion can replace, such as the identifier before the cursor, at the
same lines and characters. Replacing each character of the other language
with a space keeps the Elixir code in place.

The completions of the source are those of any Elixir source, including the
semantic metadata of its calls. Their edits apply to the document at the lines
and characters that they have in the source.

A delegation replaces the results of the other handlers and the entries of the
scope. When several handlers delegate, the first delegation in handler order
applies.

### Hover

The request has these additional fields:

| Field | Type | Description |
|---|---|---|
| `:identifier` | string or `nil` | The identifier under the cursor, as Elixir reads it: an alias such as `"MyApp.User"`, the name of a variable or a function, a keyword key or an atom without its colon, or the name after a dot. A cursor right after an identifier is on that identifier. `nil` where Elixir reads no identifier, as in the HTML of a template. |
| `:range` | range or `nil` | The range of the identifier. `nil` when `:identifier` is `nil`. |

The result is `nil`, a Markdown string, or a map:

| Field | Type | Description |
|---|---|---|
| `:contents` | string | REQUIRED. The text, in Markdown. |
| `:range` | range | The range that the hover covers. |

The documentation of an entry of the scope is the hover of its name in the
code: the name of a call entry, the key of a keyword entry, or the atom of a
literal entry, such as `:open`. Other literals, including `true`, `false`, and
`nil`, have no hover.

A string covers the range of `:identifier`. Where `:identifier` is `nil`, only
the map has a range:

```elixir
%{contents: "Renders a button.", range: range}
```

### Definition

The request has the `:identifier` and `:range` fields of the
[hover](#hover) request.

The result is a list of locations. A location is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:path` | string | REQUIRED. The path of the file. |
| `:range` | range | REQUIRED. The range in the file. |

```elixir
[%{path: "/project/lib/my_app_web/components.ex", range: range}]
```

In the user's project, the source path of a module is
`List.to_string(module.module_info(:compile)[:source])`, and the docs that
`Code.fetch_docs/1` returns contain the line of each function.

When no definition handler returns a location, go to definition uses the
entity of a [resolve](#resolve) result.

### Resolve

The resolve facet maps the identifier under the cursor to the entity that it
refers to, such as a module or a function. Hover, go to definition, find
references, and call hierarchy then treat the identifier as a reference to that
entity.

This applies to identifiers whose entity Elixir can't determine. In this
router, `PageController` refers to the module `MyApp.Web.PageController`
through the `namespace` around it, and `:index` refers to the function
`MyApp.Web.PageController.index/2`. Elixir reads `PageController` as the module
`PageController`, and `:index` as an atom:

```elixir
namespace MyApp.Web do
  route "/", PageController, :index
end
```

With a resolve handler for this router, `PageController` resolves to the
entity `%{kind: :module, module: MyApp.Web.PageController}`, and `:index` to
`%{kind: :function, module: MyApp.Web.PageController, name: :index, arity: 2}`.

The request has the `:identifier` and `:range` fields of the
[hover](#hover) request.

The result is one of:

- `%{entity: entity}` - the identifier refers to `entity`. An optional
  `:range` field is the range of the identifier, which defaults to the range
  of `:identifier`. Where `:identifier` is `nil`, the `:range` field is the
  only range.
- `%{delegate: %{source: source}}` - in a template, the code under the cursor
  is Elixir code in `source`, at the same line and character. See
  [Delegating to Elixir source](#delegating-to-elixir-source).
- `nil` - no answer

An entity is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:kind` | `:module`, `:struct`, `:function`, `:macro`, or `:type` | REQUIRED. The kind of the entity. |
| `:module` | module | REQUIRED. The module as an atom, such as `MyApp.Web.PageController`. For a function, a macro, or a type, the module that defines it. |
| `:name` | atom | REQUIRED for a function, a macro, or a type. Its name. |
| `:arity` | non-negative integer | REQUIRED for a function, a macro, or a type. Its arity. |

Modules and structs MUST NOT have `:name` or `:arity`.

```elixir
%{kind: :struct, module: MyApp.Accounts.User}
%{kind: :type, module: MyApp.Accounts.User, name: :t, arity: 0}
```

#### Delegating to Elixir source

In a template, the code under the cursor is Elixir code inside another
language. A delegation gives that code as Elixir source, under the rules of
[Delegating completion](#delegating-completion) for positions. The cursor is
then also read in the source, as in any Elixir source:

- The identifier resolves in the source, with the resolve handlers of its
  calls.
- The hovers, the definitions, and the signatures at the cursor include those
  of the source: the results of the handlers of its calls, and the
  documentation of their entries.

With a handler that delegates the code of this template, hovering `where` shows
"Filters the query.", the documentation of the entry in
[Storage](#storage):

```heex
<p>{inspect(My.Query.from(User, where: true))}</p>
```

The requests of the handlers of the source have the source as `:source`. The
source is not delegated again: after a delegation from one of its handlers,
the identifier resolves as Elixir resolves it.

### References

The references facet lists the references to an entity that Elixir can't
determine. In the router of [Resolve](#resolve), `PageController` is a
reference to `MyApp.Web.PageController`, so the references of
`MyApp.Web.PageController` include it.

References handlers are called with the files of the project that match the
contexts of their document, and are not called when there are none. A file
matches a function context by a call to the function, a language context by
its language, and a sigil context by a sigil with the name. An open file has
the text and language ID of the editor; a closed file is one that a module of
the project compiles, as `EEx.function_from_file/5` and `embed_templates` do,
or that the index has a matching call or sigil in, and its language ID
follows its extension.

| Field | Type | Description |
|---|---|---|
| `:entity` | entity | The entity to find. See [Resolve](#resolve). |
| `:files` | list of maps | The matching files, each with its `:path` and the fields of the contexts it matches. |

A file that matches a function context has `:calls`. A file that matches a
language or sigil context has `:language_id`, `:source`, the `:environments`
of [Requests](#requests), and `:sigils`: each sigil has the `:name`, `:range`
and `:content` of the `:sigil` field of [Requests](#requests), and the
`:environment` at the sigil: its `:module`, `:aliases` and `:imports`.

A call is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:position` | position | The start of the call: its name for a local call, its module for a remote call. |
| `:target` | `{module, atom, arity}` | The function of the context that the call matches. |

For that router, the request is:

```elixir
%{
  entity: %{kind: :module, module: MyApp.Web.PageController},
  files: [
    %{
      path: "/project/lib/my_app/router.ex",
      calls: [
        %{position: %{line: 2, character: 3}, target: {My.Router, :route, 3}}
      ]
    }
  ]
}
```

The result is the list of [locations](#definition) in those files that refer
to the entity.

### Signature help

The request has no additional fields. The call and the argument at the cursor
are in `:ancestors`. This handler shows the signature of `coalesce/2` inside its
parentheses, and highlights the parameter at the cursor:

```elixir
# `ancestors` go from the cursor out, so the node before the call is the
# argument that holds the cursor.
def signatures(%{ancestors: ancestors}) do
  case Enum.find_index(ancestors, &match?({:coalesce, _meta, _args}, &1)) do
    nil ->
      []

    index ->
      {:coalesce, _meta, arguments} = Enum.at(ancestors, index)
      argument = Enum.at(ancestors, index - 1)

      [
        %{
          label: "coalesce(left, right)",
          parameters: ["left", "right"],
          active_parameter: Enum.find_index(arguments, &(&1 == argument))
        }
      ]
  end
end
```

The result is a list of signatures. A signature is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:label` | string | REQUIRED. The text shown in the popup. |
| `:parameters` | list of strings | The labels of the parameters, each of which appears in `:label`. Defaults to `[]`. |
| `:active_parameter` | non-negative integer or `nil` | The zero-based index in `:parameters` of the parameter at the cursor. `nil` highlights none. |
| `:doc` | string | The description of the signature, in Markdown. |
