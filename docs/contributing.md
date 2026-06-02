# Contributing

Contributions are welcome! ZPM is written in readable Zig that matches the surrounding style, with
colocated `test {}` blocks for every module.

## Setup

Requires [Zig 0.16.0](https://ziglang.org/download/).

```bash
git clone https://github.com/NoManNayeem/ZPM.git
cd ZPM
zig build
zig test src/main.zig
```

!!! tip "Running tests"
    Use `zig test src/main.zig` for the unit suite — all `test {}` blocks are aggregated through
    `src/main.zig`. Add live-PyPI smoke tests with `zig build test -Dnetwork=true`.

## Project conventions

- **Explicit `Io`.** Any function that touches the network, filesystem, or threads receives the
  `Io` instance via `Context` — never reach for global state.
- **Arena per unit of work.** Per-command and per-resolution allocations use an `ArenaAllocator`.
- **Stdlib-first.** Prefer the Zig standard library; the only hand-written substitute is the TOML
  parser in `src/toml/`.
- **Test every module.** Add `test {}` blocks beside the code and wire new top-level modules into
  the aggregation block in `src/main.zig`.

## Workflow

1. Branch off `main`.
2. Make your change with tests.
3. Ensure `zig build` and `zig test src/main.zig` are green.
4. Open a PR describing the change and how you verified it.

## Building release binaries

The release workflow cross-compiles for all targets via `zig build`:

```bash
zig build -Doptimize=ReleaseFast -Dtarget=x86_64-linux-musl
zig build -Doptimize=ReleaseFast -Dtarget=aarch64-macos
# ... etc
```

## Code of conduct

Be kind and constructive. We're building something useful together.
