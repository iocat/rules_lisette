# rules_lisette

Bazel rules for [Lisette](https://lisette.run), a Rust-like language that
compiles to Go. The aim is one cached action per Lisette library, with no Go
round trip between Lisette targets: a downstream library compiles against an
upstream library's `.d.lis` typedef, not its emitted Go.

The plan, the verified facts behind it and the open questions are in
[docs/brief.md](docs/brief.md).

## Status

Nothing is built yet. The milestones, from the brief:

| Milestone | Deliverable | State |
| --- | --- | --- |
| M0 Reproduce | The typedef experiment, on macOS with Go 1.26+ | Passed 2026-12-20, macOS arm64, lis 0.13.2, Go 1.26 |
| M1 Extractor | `lis_typedef` for single-package libraries | Not started |
| M2 Rules | `lis_library`, `lis_binary`, toolchain, emit wrapper | Not started |
| M3 Hermetic | Sandboxed, offline actions | Not started |
| M4 Third-party Go | Typedefs for external Go modules at fetch time | Not started |

Each milestone has an acceptance test in the brief that must pass before the
next one starts. If M0 does not reproduce, stop and report.

## M0: reproduce the experiment

Needs `lis` 0.13.2 and Go 1.26 or newer on `PATH`:

```bash
cargo install lisette --version 0.13.2 --locked
experiments/m0/run.sh
```

It emits `geo`, lets the stock generator make a typedef for it, swaps in the
hand-written `experiments/m0/geo.d.lis`, and expects `lis run` to print
`6 3 7` and a non-exhaustive match on `geo.Shape` to be rejected. The stock
typedef and its path are kept in `experiments/m0/out/` for comparison.

What the run on macOS settled, of the brief's open questions:

1. It reproduces: `lis emit` exits cleanly, `lis run` prints `6 3 7`, and the
   non-exhaustive match is rejected.
2. The stock generator does not bring `Shape` back as an enum. It writes a
   plain struct with a `Tag` field, `ShapeTag` constants and `MakeShape*`
   functions, and Go-cased names (`X`, `Norm1`), so a consumer loses
   exhaustiveness. See `experiments/m0/reference/geo.stock.d.lis`.
3. The typedef directory's target segment on macOS is `darwin_arm64`.

## Constraints on the rules

Beyond the brief:

- **Sources need not sit under `src/`.** A `lis_library`'s `srcs` may be any
  `.lis` files anywhere in the repository, with no `src/` folder and no
  `lisette.toml` beside them. The emit wrapper stages them into a scratch
  project's `src/` itself.
- So **one target is one Go package**: `srcs` are staged flat. A library with
  several packages is several targets.
- Two `srcs` with the same file name are an analysis-time error.
- A `lis_binary` has exactly one `main.lis` among its `srcs`.

## Layout

| Path | What |
| --- | --- |
| `docs/brief.md` | The implementation brief |
| `experiments/m0/` | The two Lisette projects, the hand-written typedef and the script |
| `MODULE.bazel` | The Bazel module; rules_go joins it at M2 |

Planned: `lisette/` for the rules and toolchain, `tools/lis_typedef/` for the
extractor (Rust, on the `lisette-syntax` crate), `tests/` for the acceptance
tests.
