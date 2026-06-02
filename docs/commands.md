# Commands

ZPM's grammar is `zpm [options] <command> [args]`. Global flags may appear anywhere.

## `zpm init`

Scaffold a new project in the current directory.

```bash
zpm init
```

Creates `pyproject.toml` (PEP 621), an empty `zpm.lock`, and a `.gitignore`. Refuses to clobber
an existing `pyproject.toml`.

## `zpm add`

Add one or more dependencies, resolve the full graph, write the lockfile, and install.

```bash
zpm add requests
zpm add "flask>=3.0" rich
```

Each spec is a [PEP 508](https://peps.python.org/pep-0508/) requirement. ZPM merges it into
`pyproject.toml`, re-resolves, updates `zpm.lock`, and syncs `.venv`.

## `zpm remove`

Remove dependencies, re-resolve the remainder, and re-sync.

```bash
zpm remove flask
```

A package removed from the top level is still kept if it remains a transitive dependency.

## `zpm lock`

Resolve dependencies and write `zpm.lock` **without** touching the environment.

```bash
zpm lock
```

Useful in CI to verify the lock is up to date, or to regenerate it after editing `pyproject.toml`
by hand.

## `zpm sync`

Make `.venv` exactly match `zpm.lock`. Starts from a clean `.venv` so it is idempotent; cached
downloads in `~/.zpm` are reused (no re-download).

```bash
zpm sync
```

## Global options

| Flag | Effect |
|------|--------|
| `--json` | Emit machine-readable output on stdout |
| `-q`, `--quiet` | Suppress status output |
| `-v`, `-vv` | Increase verbosity |
| `-V`, `--version` | Print version |
| `-h`, `--help` | Print help |

## JSON output

With `--json`, commands emit structured data on stdout (status stays on stderr), so they pipe
cleanly:

```bash
zpm add requests --json
# {"resolved":[{"name":"requests","version":"2.32.3"}, ...]}
```
