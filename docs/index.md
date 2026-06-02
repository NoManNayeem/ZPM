# ⚡ ZPM — Zig Python Manager

**The fastest, simplest, single-binary Python package & environment manager — written in Zig.**

ZPM unifies `pip`, `venv`, `pip-tools`, `poetry`, and `pdm` into **one tool** with minimal
dependencies, maximum performance, and predictable behavior. It installs packages from PyPI,
resolves dependency graphs with a real **PubGrub** solver, produces reproducible lockfiles, and
materializes virtual environments — all from a single static binary that needs no Python to run.

```bash
zpm init           # scaffold pyproject.toml + zpm.lock
zpm add requests   # resolve → lock → install into .venv
zpm sync           # make .venv exactly match the lockfile
```

!!! note "Status"
    **v0.1 MVP** — the full `init / add / remove / lock / sync` command set works end-to-end
    against live PyPI, including compiled (manylinux/macOS/Windows) wheels and a best-effort
    source-distribution build fallback.

## Why ZPM?

```mermaid
graph LR
    subgraph TODAY["🐍 The Old Way"]
        direction TB
        A1[pip] -.-> A2[venv]
        A2 -.-> A3[pip-tools]
        A3 -.-> A4[pyenv]
        A4 -.-> A5[poetry / pdm]
    end
    subgraph ZPM["⚡ ZPM"]
        direction TB
        B1[one static binary]
    end
    TODAY ==>|unify| ZPM

    style TODAY fill:#fff3e0,stroke:#d98e0b,stroke-width:2px,color:#1a1a1a
    style ZPM fill:#e8f9ee,stroke:#3FB950,stroke-width:3px,color:#1a1a1a
    style B1 fill:#F7A41D,stroke:#d98e0b,stroke-width:2px,color:#1a1a1a
```

| Goal | How ZPM delivers |
|------|------------------|
| 🚀 **Fast** | Pure-Zig stdlib HTTP/TLS, content-addressed cache, parallel-ready I/O |
| 📦 **Single binary** | No runtime deps — cross-compiles to one static executable per platform |
| 🔒 **Reproducible** | Universal `zpm.lock` with hashes + resolution markers |
| 🧮 **Correct** | A real **PubGrub** version solver with conflict-driven backtracking |
| 🔓 **Open** | MIT licensed, ~3,700 lines of readable Zig, 100 unit tests |

## Next steps

- [Getting Started](getting-started.md) — install and run your first project
- [Commands](commands.md) — the full command reference
- [Architecture](architecture.md) — how ZPM is built
- [Resolver](resolver.md) — the PubGrub version solver
