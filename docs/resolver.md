# The Resolver (PubGrub)

ZPM ships a from-scratch Zig port of the
[PubGrub](https://github.com/dart-lang/pub/blob/master/doc/solver.md) algorithm — the same family
used by `uv` and `pdm`. It explores the version space, **learns from conflicts**, and backtracks
intelligently, producing correct results and clear "no solution" reporting.

## The solve loop

```mermaid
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
```

- **Unit propagation** — for every incompatibility, if all-but-one of its terms are satisfied,
  derive the negation of the remaining term. If all terms are satisfied, that's a conflict.
- **Conflict resolution** — walk back through the partial solution, learn a new incompatibility
  (conflict-driven clause learning), and backtrack to the decision level where it becomes unit.
- **Decision making** — pick the package with the fewest matching versions (to surface conflicts
  early), choosing the newest compatible version.

## Foundations

| Layer | Spec | What it does |
|-------|------|--------------|
| `version.zig` | PEP 440 | Parse + total ordering (epoch, pre/post/dev, local) |
| `version_set.zig` | PEP 440 | Cut-based interval sets — `==`, `!=`, `~=`, `<`, `>`, wildcards, `===` with union / intersection / complement |
| `requirement.zig` | PEP 508 | Parse `name[extras] specifier ; marker` and `@ url` forms |
| `marker.zig` | PEP 508 | Tri-state marker evaluation (`yes`/`no`/`unknown`) — the basis for forking |
| `term.zig` | PubGrub | Signed terms + incompatibilities |
| `pubgrub.zig` | PubGrub | The solver: partial solution, propagation, backtracking |

## Version sets as intervals

A `VersionSet` is a union of disjoint half-open intervals in **cut space** — a `Cut` is a position
*between* versions (just-before or just-after a version, or ±∞). This expresses inclusive/exclusive
bounds and adjacency without any synthetic "successor" version, and is closed under the union /
intersection / complement that PubGrub needs.

## Universal resolution (forking)

Because the lockfile is portable, ZPM models marker-divergent dependencies via **forking**:
resolution runs per environment in a fork space (platform × Python matrix), and results merge into
one lock annotated with `resolution-markers`. Within a fork, markers fully evaluate to booleans, so
the core solver stays single-environment.

!!! note
    v0.1 records a single host fork's resolution; the fork-merge machinery is built and tested,
    and multi-fork orchestration is the next step on the roadmap.

## Pre-releases

Per PEP 440, pre-releases (`a`/`b`/`rc`/`dev`) are excluded by default and only admitted when
explicitly requested or when no stable version satisfies a constraint.
