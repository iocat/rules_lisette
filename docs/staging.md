# How an emit is staged

What `tools/lis_emit` builds around one `lis emit`, and why. Settled by
running lis 0.13.2 with the Go 1.26.4 SDK of rules_go on macOS arm64,
20 December 2026. The regression test is `tests/rules/run.sh`.

## The scratch project

`lis emit` compiles one project (one `lisette.toml`), writes into it and keeps
state there. The wrapper makes a fresh project per action and throws it away:

| Path under the scratch folder | What |
| --- | --- |
| `project/lisette.toml` | Generated: the target's `importpath` as the project name, one line per dependency |
| `project/src/*.lis` | The target's own sources, flat |
| `project/src/<pkg>/*.lis` | The sources of each relaxed dependency |
| `project/target/.lisette/typedefs/lis@v<version>/<goos>_<goarch>/<module>@<version>/<name>.d.lis` | One staged typedef per dependency package |
| `project/target/.lisette/typedefs/lis@v<version>/<goos>_<goarch>/.warm-stamp` | See below |
| `goproxy/` | A GOPROXY directory with a stub Go module per dependency |
| `home/` | `HOME`, `GOPATH`, `GOCACHE`, `GOMODCACHE` |
| `bin/` | `PATH`: links to the SDK's `go` and `gofmt`, nothing else |

Afterwards it copies out the `.go` files the rule declared and fails if any
is missing or if `lis emit` wrote a `.go` file that was not declared. A
non-zero exit of `lis emit` is always a failure. `go.mod`, `go.sum` and
`target/.lisette/` never leave the scratch folder.

## Dependencies are declared at a version, not by path

The brief planned the local-path form, `"example.com/geo" = { path = "..." }`.
That does not work for a library:

```
ERROR: Replaced dependency in a library
 · reason: `example.com/chain/shapes` uses a `replace`, which Go ignores when this library is imported
 · help: Depend on a published version, or keep this project a binary
```

So every dependency is declared the way a published module is,
`"example.com/geo" = "v0.0.0"`, at a placeholder version (`vN.0.0` when the
module path ends in `/vN`). A third-party Go module is declared at its real
version. This has two consequences, both good:

- **No per-typedef stamp.** The stamp files that `tests/typedef/run.sh` works around (`<name>.stamp`,
  a hash of the dependency's `go.mod` and `.go` files) exist only for
  local-path dependencies (`lisette-deps`, `local_source.rs`). A typedef for a
  module at a version is keyed by that version alone, and lis reads the
  staged file as it is.
- **No path on disk for the dependency.** Nothing of the dependency has to
  exist in the project.

A local-path dependency also works for a binary: the wrapper first did it that
way, with a stub module at the declared path and both stamps computed in the
wrapper (FNV-1a over module path, declared path, `go.mod` and `.go` files).
That ran, but it is not needed and was removed.

## The warm stamp

Before compiling, lis generates every typedef the sources need in one batch,
unless `.warm-stamp` in the typedef folder says that was already done
(`workspace.rs`, `warm_typedefs`). The batch runs the stock generator with
`go run github.com/ivov/lisette/bindgen@v<version>`, which needs the network
and the dependency's Go. The wrapper writes the stamp lis expects:

```
<imported dependency packages, sorted, one per line>
--
<module> <version>, one line per declared dependency, sorted
--
<stamp of local-path modules: empty, there are none>
```

The first part comes from scanning the staged sources for `import "go:..."`
lines with a regular expression, where lis uses its parser. If the two ever
disagree, lis prints "Generating typedefs" and the wrapper fails the action
with that message instead of letting the build reach for the network.

## `go mod tidy`

`lis emit` ends by running `go mod tidy` in `target/`, and exits 1 if it
fails. It has to resolve, with no network:

- the prelude, `github.com/ivov/lisette/prelude` at the compiler's version:
  from the toolchain's GOPROXY directory (`@lis_prelude//:goproxy`), fetched
  by checksum;
- each dependency: from a stub module the wrapper writes into a second
  GOPROXY directory. The stub is a `go.mod` and one empty package per
  imported package. `go mod tidy` only checks that an import resolves to a
  package, so the dependency's Go is not needed, and is not an input;
- the standard library: from the SDK's `src/`, which is why the SDK sources
  are inputs of the emit action.

`GOPROXY` is the two directories as `file://` URLs, with `GOSUMDB=off`,
`GOFLAGS=-mod=mod`, `GOTOOLCHAIN=local` and `GOENV=off`.

## Relaxed libraries

A relaxed library has no typedef. Its sources are staged as the package
`src/<last segment of importpath>/` of each consumer's project, so the
consumer imports it as `import "<name>"` and calls it with the source
spelling (`loose.or_zero`, not `loose.OrZero`). lis emits it as the Go package
`<consumer's importpath>/<name>`, which the rule compiles as an archive of
its own before the consumer's. Checked by hand first, then in
`examples/relaxed`.

## Not covered

- Cross-compilation: lis and the wrapper assume the exec platform's
  `<goos>_<goarch>` for the typedef folder; `lis emit --target` is not used.
- The staged-typedef location is internal to lis and has its version in the
  path. A new lis version has to be checked against this file.
