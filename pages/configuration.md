# Configuration

Expert supports the following configuration options.

## Settings Schema

```json
{
  "workspaceSymbols": {
    "minQueryLength": 2
  },
  "logLevel": "info",
  "fileLogLevel": "info",
  "elixirSourcePath": "/path/to/elixir/source",
  "elixirExecutablePath": "/absolute/path/to/elixir",
  "erlangExecutablePath": "/absolute/path/to/erl",
  "autoFetchDependencies": true,
  "enableCompilation": true,
  "compileOnType": true
}
```

## Available Settings

| Setting | Type | Default | Description |
|---------|------|---------|-------------|
| `workspaceSymbols.minQueryLength` | integer | `2` | Minimum characters required before workspace symbol search returns results. Set to `0` to return all symbols with an empty query. |
| `logLevel` | string | `"info"` | Minimum severity of log messages forwarded to the editor. Valid values: `"error"`, `"warning"`, `"info"`, `"log"`. |
| `fileLogLevel` | string | `"debug"` | Minimum severity of log messages written to the log file (`.expert/expert.log`). Valid values: `"debug"`, `"info"`, `"warning"`, `"error"`, `null`. Sending `null` resets log level to default. |
| `elixirSourcePath` | string | `null` | Path to a local Elixir source directory. When set, go-to-definition on Elixir standard library modules will navigate to source files in this directory instead of returning no result. Should be an absolute path. |
| `elixirExecutablePath` | string | `null` | Path to the Elixir executable Expert should use for building and running project engines. Sending `null` clears the override. Expert uses the path as provided and does not validate it. |
| `erlangExecutablePath` | string | `null` | Path to the Erlang `erl` executable Expert should use when resolving the project Erlang runtime. Sending `null` clears the override. Expert uses the path as provided and does not validate it. |
| `autoFetchDependencies` | boolean | `true` | Automatically run `mix deps.get` when project engine startup fails because dependencies are missing or stale. |
| `enableCompilation` | boolean | `true` | Start the project Engine and compile project code. When disabled, Expert indexes BEAM files from the project's build path and updates the index after external compilation. |
| `compileOnType` | boolean | `true` | Compile eligible open documents after each change to provide file-level diagnostics. Disable this to avoid transient compiler diagnostics while typing.

## Extensions

[Extensions](extensions.md) that a project's dependencies define are enabled
automatically. A project can disable them under the `:expert` key of
`project/0` in its `mix.exs`:

```elixir
def project do
  [
    app: :my_app,
    deps: deps(),
    expert: [
      extensions: [
        expert_credo: false,
        my_lint: [did_open: false]
      ]
    ]
  ]
end
```

Each key of `:extensions` is the application that defines an extension. `false`
disables the extension, and a keyword list disables the document facets and
`:did_compile` when they are set to `false`. Saved changes to these settings
apply after the next build.

`did_change: [delay: milliseconds]` sets the time without changes to a document
before the handlers of `:did_change` run, and overrides the extension's default:

```elixir
expert: [extensions: [my_lint: [did_change: [delay: 1_000]]]]
```

Handlers of `:did_compile`, such as Dialyzer's, run after the project builds.
`did_compile: [delay: milliseconds]` sets the time without builds before they
run, and overrides the extension's default:

```elixir
expert: [extensions: [expert_dialyzer: [did_compile: [delay: 30_000]]]]
```

In an umbrella, each child's `mix.exs` can set `:extensions` too. A child's
setting for an application replaces the root's for the documents of that
child. An extension applies to a child only when the child depends on its
application.
