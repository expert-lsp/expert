# Extensions

> [!WARNING]
> This feature is experimental and may have breaking changes in any release.

Extensions are code in a project or in one of its dependencies that runs when
documents open, change, save, and close. They can return diagnostics for those
documents, such as the issues that a linter finds.

[Semantic metadata](semantic-metadata.md) describes what code means, and has
its own format.

This document specifies version 1 of the extension manifest.

## Conventions

The key words "MUST", "MUST NOT", "REQUIRED", "SHOULD", "SHOULD NOT",
"RECOMMENDED", "MAY", and "OPTIONAL" in this document are to be interpreted as
described in [BCP 14](https://www.rfc-editor.org/info/bcp14) when, and only
when, they appear in all capitals.

A field that is not marked as REQUIRED is OPTIONAL. Maps defined by this
specification MUST NOT contain fields other than the ones listed for them.

A manifest that does not conform to this specification is invalid, and it is
ignored.

## Storage

Manifests are stored in the `:expert_extension` module attribute. The
attribute MUST be registered with `accumulate: true` and `persist: true`.

Each value of the attribute is a tuple `{:expert_extension_v1, manifest}`.
An application MAY have manifests in several modules, and they are merged.

```elixir
defmodule MyLint.Expert do
  Module.register_attribute(__MODULE__, :expert_extension,
    accumulate: true,
    persist: true
  )

  @lint [%{handler: {__MODULE__, :lint, 1}, documents: [%{language_id: "elixir"}]}]

  @expert_extension {:expert_extension_v1,
                     %{
                       facets: %{
                         initialize: [{__MODULE__, :initialize, 1}],
                         did_open: @lint,
                         did_save: @lint
                       }
                     }}

  def initialize(%{projects: projects}), do: MyLint.load_config(projects)

  def lint(%{source: source}), do: %{diagnostics: MyLint.check(source)}
end
```

## Manifest

| Field | Type | Description |
|---|---|---|
| `:facets` | map of facet to list of registrations | REQUIRED. The handlers of each facet. |

A facet is an editor feature that an extension takes part in. The functions
registered for a facet are its handlers.

| Facet | Registration | Handlers are called |
|---|---|---|
| `:initialize` | `{module, function, 1}` | Once, before any other handler of the application |
| `:shutdown` | `{module, function, 1}` | When the application stops applying to the project |
| `:did_open` | document registration | When a document opens |
| `:did_change` | document registration | When a document changes |
| `:did_save` | document registration | When a document is saved |
| `:did_close` | document registration | When a document closes |
| `:did_compile` | post-compile registration | After the project builds successfully |

A document registration is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:handler` | `{module, function, 1}` | REQUIRED. The handler. |
| `:documents` | list of selectors | REQUIRED. The documents that the handler applies to. MUST NOT be empty. |
| `:delay` | non-negative integer | The time without changes to the document, in milliseconds, before a `:did_change` handler is called. Defaults to `300`. The project's settings can override it. It has no effect on other facets. |

A post-compile registration is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:handler` | `{module, function, 1}` | REQUIRED. The handler. |
| `:delay` | non-negative integer | The time without builds, in milliseconds, before the handler is called. Defaults to `0`. The project's settings can override it. |

A selector is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:language_id` | string | REQUIRED. The language ID of the documents, such as `"elixir"` or `"phoenix-heex"`. The language ID of `.exs` documents is `"elixir-script"`. |

Facets other than the ones listed here are ignored.

## Where extensions apply

A document registration applies to a document when one of its selectors
matches the document, and the application that defines it is enabled for the
document.

An application is enabled for a document when the Mix project that contains the
document is that application, or depends on it directly or transitively, and
the project's settings don't disable it. In an umbrella, the project that
contains a document is the child whose directory contains it. Other documents
belong to the umbrella root. See [Configuration](configuration.md#extensions)
for the settings.

## Handlers

A handler takes one argument, a request map, and runs in the project, with the
current code of its module.

- Handlers MUST NOT call `Mix` functions. Mix's state is global, and the
  project's builds use it. The request carries the paths that a handler needs.
- Handlers are called when their event happens, and calls have no time limit.
  Calls for different events MAY run at the same time, also for the same
  document. An application that needs an order between its calls, or a limit on
  how many run at once, provides it.
- If an application has `:initialize` handlers, the events before they finish
  are ignored. Its `:did_open` handlers are then called with the current text of
  the documents that are open.
- The calls that still run are stopped before `:shutdown` is called, including
  `:initialize`. `:shutdown` is also called when `:initialize` failed or was
  stopped.
- The handlers that an application registers for the same facet are called one
  at a time, in the order of their registration.
- Each call runs in its own process, and the processes linked to it can end with
  it. An application that needs processes between calls SHOULD start them as an
  OTP application, with `Application.ensure_all_started/1` in `:initialize`, and
  stop it with `Application.stop/1` in `:shutdown`.
- `:did_compile` handlers are called after the longest delay of the
  application's handlers, and a build that starts during the delay restarts it.
  When a later build finishes while they run, they are called again for it, and
  results that arrive after the results of a later build are ignored.
- Consecutive changes of a document MAY arrive as one `:did_change` with the
  latest text. The longest delay of the application's `:did_change` handlers for
  a document applies to all of them.
- A handler fails when it raises, exits, or returns `{:error, reason}`.
- When an `:initialize` handler fails, the other handlers of its application are
  not called, and `:initialize` is called again after the next build.

### Requests

The request of `:initialize` and `:shutdown` has these fields:

| Field | Type | Description |
|---|---|---|
| `:root_path` | string | The root directory of the project. |
| `:projects` | list of maps | The Mix projects that the application is enabled for, each with its `:app` name and its `:path`. `:app` is `nil` for an umbrella root. |

`:shutdown` receives the same projects as the `:initialize` call before it.
When the projects that an application is enabled for change, or its settings
change, the application is shut down and initialized again.

The request of `:did_compile` has these fields:

| Field | Type | Description |
|---|---|---|
| `:facet` | atom | `:did_compile`. |
| `:root_path` | string | The root directory of the project. |
| `:storage_path` | string | A directory for the application's files, such as caches. It exists, and its contents are kept between builds. |
| `:build_path` | string | The build directory of the project. |
| `:config` | keyword list | The configuration that `project/0` returns in the project's `mix.exs`. |
| `:apps` | list of maps | The applications of the project, each with its `:app` name, its source `:path`, and the `:ebin` directory of its compiled modules. Umbrellas have one for each child. |
| `:dependencies` | list of maps | The dependencies of the project, each with its `:app` name and its `:ebin` directory. |

The requests of document facets have these fields:

| Field | Type | Description |
|---|---|---|
| `:facet` | atom | The facet that the handler is called for, such as `:did_open`. |
| `:uri` | string | The URI of the document. |
| `:path` | string | The path of the document. |
| `:language_id` | string | The language ID of the document. |
| `:version` | integer | The version of the document. |
| `:source` | string | The text of the document. |
| `:app` | string or `nil` | The application of the Mix project that contains the document. `nil` for an umbrella root. |
| `:app_path` | string | The directory of that Mix project. |
| `:root_path` | string | The root directory of the project. |

### Results

The result of an `:initialize` handler only tells whether it succeeded.
`{:error, reason}` is a failure, and any other result is a success, whose
contents are ignored. The results of `:shutdown` and `:did_close` are ignored.

The result of a `:did_open`, `:did_change`, or `:did_save` handler is `nil` or
a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:diagnostics` | list of diagnostics | The diagnostics of the document. They replace the ones that the handler returned before. |

A result without `:diagnostics`, or a failure, keeps the handler's previous
diagnostics. So does a result that arrives after the document changed. A handler
is identified by its module and function, so a function registered for several
facets has one set of diagnostics. The diagnostics of a document are removed
when it closes. When a document changes, the diagnostics of the handlers
that are not called for `:did_change` are removed from it.

The result of a `:did_compile` handler is `nil` or a map with the same
`:diagnostics` field. Its diagnostics can be in any file of the project, and
they replace all of the diagnostics that the handler returned before. The ones
in files that changed after the handler was called, or that have unsaved
changes, are ignored.

A diagnostic is a map with these fields:

| Field | Type | Description |
|---|---|---|
| `:path` | string | REQUIRED in the results of `:did_compile` handlers. The path of the file. |
| `:range` | range | REQUIRED. The text that the diagnostic covers, as described in [Positions and ranges](semantic-metadata.md#positions-and-ranges). |
| `:message` | string | REQUIRED. The message. |
| `:severity` | `:error`, `:warning`, `:information`, or `:hint` | The severity. Defaults to `:warning`. |
| `:source` | string | The name shown with the diagnostic. Defaults to the name of the application. |
