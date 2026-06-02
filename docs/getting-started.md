# Getting Started

## Installation

### From a release binary (recommended)

Download the single static binary for your platform from the
[latest release](https://github.com/NoManNayeem/ZPM/releases/latest):

| Platform | Asset |
|----------|-------|
| 🐧 Linux x86_64 | `zpm-linux-x86_64` |
| 🐧 Linux ARM64 | `zpm-linux-aarch64` |
| 🍎 macOS Intel | `zpm-macos-x86_64` |
| 🍎 macOS Apple Silicon | `zpm-macos-aarch64` |
| 🪟 Windows x64 | `zpm-windows-x86_64.exe` |

=== "Linux / macOS"

    ```bash
    curl -L https://github.com/NoManNayeem/ZPM/releases/latest/download/zpm-linux-x86_64 -o zpm
    chmod +x zpm
    sudo mv zpm /usr/local/bin/
    zpm --version
    ```

=== "Windows (PowerShell)"

    ```powershell
    Invoke-WebRequest `
      https://github.com/NoManNayeem/ZPM/releases/latest/download/zpm-windows-x86_64.exe `
      -OutFile zpm.exe
    .\zpm.exe --version
    ```

### Build from source

Requires [Zig 0.16.0](https://ziglang.org/download/).

```bash
git clone https://github.com/NoManNayeem/ZPM.git
cd ZPM
zig build -Doptimize=ReleaseFast
./zig-out/bin/zpm --version
```

## Your first project

```bash
# 1. Initialize — creates pyproject.toml, zpm.lock, .gitignore
zpm init

# 2. Add dependencies — resolves, locks, and installs into .venv
zpm add requests "flask>=3.0"

# 3. Run code in the environment (no activation needed)
.venv/bin/python -c "import requests; print(requests.__version__)"
```

!!! tip "No activation required"
    Installed console scripts and the interpreter use absolute paths, so `.venv/bin/python`
    works directly — no `source .venv/bin/activate` needed.

## Reproducing an environment

Commit `pyproject.toml` and `zpm.lock`. On another machine:

```bash
zpm sync     # rebuilds .venv to exactly match zpm.lock
```

## Configuration

| Variable | Purpose |
|----------|---------|
| `ZPM_HOME` | Override the cache/data root (default `~/.zpm`) |
| `ZPM_INDEX_URL` | Override the package index (default `https://pypi.org/simple`) |

## Known v0.1 limitations

- Source distributions are built **best-effort** via a Python found on `PATH` (needs pip).
- The universal lock currently records a single host fork's resolution.
- Windows console-script `.exe` launchers and managed Python downloads are post-v0.1.
