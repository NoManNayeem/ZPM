<div align="center">

# ⚡ ZPM — Zig Python Manager

**The fastest, simplest, single-binary Python package & environment manager — written in Zig.**

[![Zig](https://img.shields.io/badge/Zig-0.16.0-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![CI](https://github.com/NoManNayeem/ZPM/actions/workflows/ci.yml/badge.svg)](https://github.com/NoManNayeem/ZPM/actions/workflows/ci.yml)
[![Tests](https://img.shields.io/badge/tests-100%20passing-3FB950)](#testing)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-8957E5)](https://nomannayeem.github.io/ZPM/)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-3FB950.svg)](CONTRIBUTING.md)
[![Platforms](https://img.shields.io/badge/platforms-linux%20%7C%20macos%20%7C%20windows-555)](#installation)

*Resolve. Lock. Sync. — one static binary, no Python required to run it.*

</div>

---

## ✨ What is ZPM?

ZPM unifies `pip`, `venv`, `pip-tools`, `poetry`, and `pdm` into **one tool** with minimal
dependencies, maximum performance, and predictable behavior. It installs packages from PyPI,
resolves dependency graphs with a real **PubGrub** solver, produces reproducible lockfiles, and
materializes virtual environments — all without needing pip, setuptools, or virtualenv at runtime.

```bash
zpm init           # scaffold pyproject.toml + zpm.lock
zpm add requests   # resolve → lock → install into .venv
zpm sync           # make .venv exactly match the lockfile
```

> [!NOTE]
> **Status:** v0.1 MVP — the full `init / add / remove / lock / sync` command set works
> end-to-end against live PyPI, including compiled (manylinux/macOS/Windows) wheels and a
> best-effort source-distribution build fallback.

---

## 🎯 Why ZPM?

```mermaid
%%{init: {'theme':'base', 'themeVariables': {'primaryColor':'#F7A41D','primaryTextColor':'#1a1a1a','primaryBorderColor':'#d98e0b','lineColor':'#8957E5','fontSize':'15px'}}}%%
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

---

## 🏗️ Architecture

ZPM is a clean pipeline of focused subsystems. Everything below `Commands` is pure library code
with no global state — each layer takes an explicit `Io` instance (Zig 0.16's I/O model).

```mermaid
%%{init: {'theme':'base', 'themeVariables': {'primaryColor':'#8957E5','primaryTextColor':'#fff','primaryBorderColor':'#6e40c9','lineColor':'#F7A41D','fontSize':'14px'}}}%%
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

---

## 🔄 How `zpm add` works

```mermaid
%%{init: {'theme':'base', 'themeVariables': {'primaryColor':'#3FB950','primaryTextColor':'#1a1a1a','lineColor':'#8957E5','fontSize':'14px'}}}%%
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

---

## 📥 Installation

### From a release binary (recommended)

Download the single static binary for your platform from the
[**latest release**](https://github.com/NoManNayeem/ZPM/releases/latest):

| Platform | Asset |
|----------|-------|
| 🐧 Linux x86_64 | `zpm-linux-x86_64` |
| 🐧 Linux ARM64 | `zpm-linux-aarch64` |
| 🍎 macOS Intel | `zpm-macos-x86_64` |
| 🍎 macOS Apple Silicon | `zpm-macos-aarch64` |
| 🪟 Windows x64 | `zpm-windows-x86_64.exe` |

```bash
# Example: Linux x86_64
curl -L https://github.com/NoManNayeem/ZPM/releases/latest/download/zpm-linux-x86_64 -o zpm
chmod +x zpm
sudo mv zpm /usr/local/bin/
zpm --version
```

### Build from source

Requires [**Zig 0.16.0**](https://ziglang.org/download/).

```bash
git clone https://github.com/NoManNayeem/ZPM.git
cd ZPM
zig build -Doptimize=ReleaseFast
./zig-out/bin/zpm --version
```

---

## 🚀 Quick Start

```bash
# 1. Initialize a project
zpm init

# 2. Add dependencies (resolves, locks, and installs)
zpm add requests "flask>=3.0"

# 3. Reproduce the environment elsewhere from the lockfile
zpm sync

# 4. Remove a dependency
zpm remove flask

# 5. Re-resolve and write the lockfile without installing
zpm lock
```

The created `.venv` works without activation — just call `.venv/bin/python` directly:

```bash
.venv/bin/python -c "import requests; print(requests.__version__)"
```

---

## 📋 Commands

| Command | Description |
|---------|-------------|
| `zpm init` | Scaffold `pyproject.toml`, `zpm.lock`, and `.gitignore` |
| `zpm add <pkg>...` | Add dependencies → resolve → lock → install |
| `zpm remove <pkg>...` | Remove dependencies → re-resolve → re-sync |
| `zpm lock` | Resolve dependencies and write `zpm.lock` (no install) |
| `zpm sync` | Make `.venv` exactly match `zpm.lock` |

**Global flags:** `--json` (machine output), `-q/--quiet`, `-v/-vv` (verbosity),
`-V/--version`, `-h/--help`.

**Environment variables:** `ZPM_HOME` (override `~/.zpm`), `ZPM_INDEX_URL` (override the PyPI
index, e.g. for a mirror).

---

## 🧠 The Resolver (PubGrub)

ZPM ships a from-scratch Zig port of the [PubGrub](https://github.com/dart-lang/pub/blob/master/doc/solver.md)
algorithm (the same family used by `uv` and `pdm`). It explores the version space, **learns from
conflicts**, and backtracks intelligently — producing correct results and clear errors.

```mermaid
%%{init: {'theme':'base', 'themeVariables': {'primaryColor':'#8957E5','primaryTextColor':'#fff','lineColor':'#F7A41D','fontSize':'14px'}}}%%
stateDiagram-v2
    direction LR
    [*] --> UnitPropagation
    UnitPropagation --> Decision: no conflict
    UnitPropagation --> ConflictResolution: incompatibility satisfied
    ConflictResolution --> Backtrack: learn new incompatibility
    Backtrack --> UnitPropagation
    Decision --> UnitPropagation: pick a version
    Decision --> [*]: all packages decided ✅
    ConflictResolution --> [*]: conflict reaches root ❌ no solution

    classDef happy fill:#3FB950,color:#1a1a1a
    classDef sad fill:#F85149,color:#fff
```

Built on solid foundations: **PEP 440** version comparison, **PEP 508** requirement parsing with
tri-state marker evaluation, and **cut-based interval `VersionSet`s** closed under union /
intersection / complement.

---

## 🗂️ Storage Layout

```mermaid
%%{init: {'theme':'base', 'themeVariables': {'primaryColor':'#DB61A2','primaryTextColor':'#fff','lineColor':'#8957E5','fontSize':'13px'}}}%%
graph TD
    ROOT["🏠 ~/.zpm/"]:::root
    ROOT --> CACHE["📦 cache/"]:::dir
    CACHE --> WHEELS["wheels/ — content-addressed by SHA-256"]:::leaf
    CACHE --> INDEX["index/ — cached PEP 691 JSON"]:::leaf
    CACHE --> SDISTS["sdists/"]:::leaf
    ROOT --> TMP["⚙️ tmp/ — atomic staging (temp→rename)"]:::leaf
    ROOT --> PY["🐍 python/ — managed interpreters (post-v0.1)"]:::leaf

    classDef root fill:#F7A41D,stroke:#d98e0b,color:#1a1a1a,stroke-width:2px
    classDef dir fill:#DB61A2,stroke:#bf4b8a,color:#fff,stroke-width:2px
    classDef leaf fill:#fce4f0,stroke:#bf4b8a,color:#1a1a1a
```

Artifacts are keyed by their **verified SHA-256**, so identical wheels deduplicate across projects
and a present file is known-good. Writes are crash-safe (temp-then-rename).

---

## 🔒 Reproducibility

ZPM produces a **universal `zpm.lock`** (TOML) recording exact versions, content hashes, source
URLs, and resolution markers — so `zpm sync` rebuilds an identical environment anywhere.

```toml
version = 1
revision = 1
requires-python = ">=3.9"

[[package]]
name = "requests"
version = "2.32.3"

[[package.wheels]]
url = "https://files.pythonhosted.org/.../requests-2.32.3-py3-none-any.whl"
hash = "sha256:..."
size = 64928
```

---

## 🧪 Testing

```bash
# Run the full unit suite (100 tests)
zig test src/main.zig

# Enable live-PyPI smoke tests
zig build test -Dnetwork=true
```

> [!TIP]
> Use `zig test src/main.zig` for the unit suite. All `test {}` blocks are aggregated through
> `src/main.zig`.

---

## 📚 Documentation

Full docs are published via **GitHub Pages**: **https://nomannayeem.github.io/ZPM/**

To build/serve the docs locally:

```bash
pip install mkdocs-material
mkdocs serve      # http://127.0.0.1:8000
```

---

## 🛣️ Roadmap

```mermaid
%%{init: {'theme':'base', 'themeVariables': {'primaryColor':'#58A6FF','primaryTextColor':'#1a1a1a','lineColor':'#8957E5','fontSize':'14px'}}}%%
timeline
    title ZPM Roadmap
    section v0.1 ✅ Shipped
        Core resolver : PubGrub + PEP 440/508
        Commands : init / add / remove / lock / sync
        Wheels + sdist : tags + build fallback
    section v0.2 Next
        Managed Python : python-build-standalone
        Windows launchers : .exe console scripts
        Two-layer cache : clone / hardlink installs
    section v0.3 Later
        Universal locks : multi-platform forking
        Private indexes : Artifactory / DevPI
        Benchmarks : vs uv / pip
```

---

## 🤝 Contributing

**ZPM is a public, open-source project — everyone is welcome to use it, file issues, and send
pull requests.** 🎉

- 🐛 [Report a bug](https://github.com/NoManNayeem/ZPM/issues/new?template=bug_report.yml)
- 💡 [Request a feature](https://github.com/NoManNayeem/ZPM/issues/new?template=feature_request.yml)
- 💬 [Ask / discuss](https://github.com/NoManNayeem/ZPM/discussions)
- 🔧 Open a [pull request](https://github.com/NoManNayeem/ZPM/pulls)

See **[CONTRIBUTING.md](CONTRIBUTING.md)** for the full guide and
**[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)** for community standards. The codebase favors readable
Zig that matches the surrounding style, with colocated `test {}` blocks for every module.

```bash
git clone https://github.com/NoManNayeem/ZPM.git
cd ZPM
zig build && zig test src/main.zig
```

---

## 📄 License

[MIT](LICENSE) © Nayeem Sujon

<div align="center">
<sub>Built with ⚡ Zig 0.16 · Inspired by <a href="https://github.com/astral-sh/uv">uv</a></sub>
</div>
