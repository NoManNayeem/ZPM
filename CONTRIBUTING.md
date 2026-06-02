# Contributing to ZPM

Thanks for your interest in contributing! ZPM is a public, open-source project and welcomes
issues, pull requests, and discussion from anyone. 🎉

## Ways to contribute

- 🐛 **Report a bug** — open an [issue](https://github.com/NoManNayeem/ZPM/issues/new/choose)
  using the Bug Report template.
- 💡 **Request a feature** — open an issue using the Feature Request template.
- 📖 **Improve docs** — edits to `docs/` and `README.md` are very welcome.
- 🔧 **Send a pull request** — fix a bug or implement a feature (see below).

## Development setup

Requires [Zig 0.16.0](https://ziglang.org/download/).

```bash
git clone https://github.com/NoManNayeem/ZPM.git
cd ZPM
zig build
zig test src/main.zig    # run the unit suite (100 tests)
```

> Use `zig test src/main.zig` for the unit suite — all `test {}` blocks are aggregated through
> `src/main.zig`. Add live-PyPI smoke tests with `zig build test -Dnetwork=true`.

## Project conventions

- **Explicit `Io`.** Any function that touches the network, filesystem, or threads receives the
  `Io` instance via `Context` — never reach for global state.
- **Arena per unit of work.** Per-command and per-resolution allocations use an `ArenaAllocator`.
- **Stdlib-first.** Prefer the Zig standard library; the only hand-written substitute is the TOML
  parser in `src/toml/`.
- **Test every module.** Add `test {}` blocks beside the code and wire new top-level modules into
  the aggregation block in `src/main.zig`.
- **Match surrounding style.** Comment density, naming, and idioms should read like the file you're
  editing.

## Pull request process

1. Fork the repo and create a topic branch off `main`.
2. Make your change **with tests**.
3. Ensure `zig build` and `zig test src/main.zig` are green.
4. Open a PR using the template; describe the change and how you verified it.
5. A maintainer will review. Be responsive to feedback — we aim to keep PRs moving.

By contributing, you agree that your contributions are licensed under the project's
[MIT License](LICENSE).

## Code of conduct

This project follows the [Contributor Covenant](CODE_OF_CONDUCT.md). Be kind and constructive.
