# Architecture

ZPM is a clean pipeline of focused subsystems. Everything below `Commands` is pure library code
with no global state — each layer takes an explicit `Io` instance (Zig 0.16's I/O model).

```mermaid
flowchart TD
    CLI([🖥️ CLI<br/>args + dispatch]):::cli
    CMD[📋 Commands<br/>init · add · remove · lock · sync]:::cmd

    subgraph RESOLVE["🧮 Resolver"]
        PG[PubGrub solver]:::core
        VER[PEP 440 versions]:::core
        REQ[PEP 508 requirements]:::core
        MK[Markers + forking]:::core
    end

    subgraph FETCH["🌐 Registry"]
        RC[HTTP client + TLS]:::net
        API[PEP 691 JSON API]:::net
        MD[PEP 658 metadata]:::net
    end

    subgraph INSTALL["📦 Install"]
        CACHE[Content-addressed cache]:::store
        WHEEL[Wheel installer]:::store
        TAGS[PEP 425/600 tags]:::store
        SDIST[sdist build fallback]:::store
        VENV[venv create]:::store
    end

    LOCK[(🔒 zpm.lock)]:::data
    PROJ[(📄 pyproject.toml)]:::data

    CLI --> CMD
    CMD --> RESOLVE
    CMD --> PROJ
    RESOLVE --> FETCH
    RESOLVE --> LOCK
    CMD --> INSTALL
    INSTALL --> FETCH
    FETCH --> CACHE

    classDef cli fill:#F7A41D,stroke:#d98e0b,color:#1a1a1a,stroke-width:2px
    classDef cmd fill:#58A6FF,stroke:#1f6feb,color:#1a1a1a,stroke-width:2px
    classDef core fill:#8957E5,stroke:#6e40c9,color:#fff,stroke-width:2px
    classDef net fill:#3FB950,stroke:#2ea043,color:#1a1a1a,stroke-width:2px
    classDef store fill:#DB61A2,stroke:#bf4b8a,color:#fff,stroke-width:2px
    classDef data fill:#F0883E,stroke:#db6d28,color:#1a1a1a,stroke-width:2px
```

## Source layout

```text
src/
  main.zig            entry point — builds Context, dispatches
  context.zig         Io + allocators + environ + paths + UI
  cli/                args, dispatch, ui
  commands/           init · add · remove · lock · sync · common
  resolver/           version · version_set · requirement · marker
                      term · pubgrub · fork · registry_ids · provider
  registry/           client · simple_api · models   (PEP 691 / 658)
  wheel/              filename · tags · metadata · install   (PEP 425/427/600)
  venv/               create                          (PEP 405)
  cache/              manager · hash                  (content-addressed, SHA-256)
  lockfile/           lockfile                        (universal zpm.lock)
  project/            project                         (pyproject.toml, PEP 621)
  toml/               toml                            (minimal hand-written parser/writer)
  sdist/              build                           (PEP 517 best-effort)
  python/             discover                        (locate base interpreter)
  util/               paths
```

## Design principles

- **Explicit `Io`.** Zig 0.16 routes all I/O through a `std.Io` instance. ZPM threads one
  `Io.Threaded` through every layer that touches the network, filesystem, or threads.
- **Arena per unit of work.** Resolution and per-command work use an `ArenaAllocator`, freed in
  one shot — no per-object ownership bookkeeping.
- **Stdlib-first.** HTTP, TLS, zip, deflate, JSON, SHA-256, and progress all come from the Zig
  standard library. The only would-be external dependency — a TOML parser — is hand-written.
- **Layered, testable.** `commands/` orchestrate; they never call stdlib I/O directly. Every
  module ships colocated `test {}` blocks (100 tests total).

## The `zpm add` flow

```mermaid
sequenceDiagram
    autonumber
    participant U as 👤 You
    participant Z as ⚡ ZPM
    participant P as 🐍 PyPI
    participant V as 📦 .venv

    U->>Z: zpm add requests
    Z->>Z: parse + add to pyproject.toml
    Z->>P: GET /simple/requests/ (PEP 691 JSON)
    P-->>Z: versions + wheels + hashes
    loop PubGrub resolution
        Z->>P: fetch METADATA (PEP 658)
        P-->>Z: Requires-Dist
        Z->>Z: solve constraints + backtrack on conflict
    end
    Z->>Z: write zpm.lock
    par download + verify
        Z->>P: download wheels
        P-->>Z: .whl bytes
        Z->>Z: verify SHA-256
    end
    Z->>V: create venv + install
    Z-->>U: ✅ Installed 5 packages
```
