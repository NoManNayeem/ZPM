# Lockfile & Reproducibility

ZPM produces a **universal `zpm.lock`** (TOML) recording exact versions, content hashes, source
URLs, and resolution markers — so `zpm sync` rebuilds an identical environment anywhere.

## Format

```toml
version = 1            # schema version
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

A package row carries its wheels (with hashes and sizes) and, for universal resolution, the markers
under which it applies.

## Content-addressed cache

```mermaid
graph TD
    ROOT["🏠 ~/.zpm/"]:::root
    ROOT --> CACHE["📦 cache/"]:::dir
    CACHE --> WHEELS["wheels/ — keyed by SHA-256"]:::leaf
    CACHE --> INDEX["index/ — cached PEP 691 JSON"]:::leaf
    CACHE --> SDISTS["sdists/"]:::leaf
    ROOT --> TMP["⚙️ tmp/ — atomic staging (temp→rename)"]:::leaf
    ROOT --> PY["🐍 python/ — managed interpreters (post-v0.1)"]:::leaf

    classDef root fill:#F7A41D,stroke:#d98e0b,color:#1a1a1a,stroke-width:2px
    classDef dir fill:#DB61A2,stroke:#bf4b8a,color:#fff,stroke-width:2px
    classDef leaf fill:#fce4f0,stroke:#bf4b8a,color:#1a1a1a
```

Artifacts are keyed by their **verified SHA-256**, so identical wheels deduplicate across projects
and a present file is known-good. Writes are crash-safe: bytes stream to a temp file, then an
atomic rename commits them into place.

## Integrity

| Encoding | Where | Used for |
|----------|-------|----------|
| hex SHA-256 | PyPI index / `zpm.lock` | verifying downloads before unpacking |
| base64-urlsafe (no pad) | wheel `RECORD` | per-file integrity inside a wheel |

ZPM verifies the downloaded wheel's SHA-256 against the index hash **before** unpacking. (Zig's
zip extractor does not verify CRC, so the content hash is the guarantee.)

## Reproducible workflow

```mermaid
flowchart LR
    A[edit pyproject.toml] --> B[zpm lock]
    B --> C[(zpm.lock)]
    C --> D[commit to VCS]
    D --> E[zpm sync on any machine]
    E --> F[📦 identical .venv]

    style C fill:#F0883E,stroke:#db6d28,color:#1a1a1a,stroke-width:2px
    style F fill:#3FB950,stroke:#2ea043,color:#1a1a1a,stroke-width:2px
```
