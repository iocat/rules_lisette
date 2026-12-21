// lis_emit runs `lis emit` for one Bazel target.
//
// `lis emit` compiles a whole project, writes into the project directory and
// keeps state there, so this wrapper builds a scratch project, runs the
// compiler in it and copies out only the declared .go files:
//
//	<scratch>/project/lisette.toml          generated
//	<scratch>/project/src/*.lis             the target's own sources, flat
//	<scratch>/project/src/<pkg>/*.lis       sources of relaxed dependencies
//	<scratch>/project/target/.lisette/...   the staged typedefs and the warm stamp
//	<scratch>/goproxy                       a stub Go module per typedef dependency
//	<scratch>/home                          HOME, GOPATH, GOCACHE, GOMODCACHE
//
// A dependency reaches the compiler as a typedef only: it is declared like a
// published module at a placeholder version, its typedef is staged where lis
// caches typedefs of such modules, and `go mod tidy` finds a stub module for
// it in a GOPROXY directory. The dependency's Go is never an input. See
// docs/staging.md.
//
// Standard library only: it is built for the exec platform by rules_go.
package main

import (
	"archive/zip"
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
)

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(v string) error { *m = append(*m, v); return nil }

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "lis_emit:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	// Bazel passes long argument lists as @file, one argument per line.
	if len(args) == 1 && strings.HasPrefix(args[0], "@") {
		data, err := os.ReadFile(args[0][1:])
		if err != nil {
			return err
		}
		args = strings.Split(strings.TrimRight(string(data), "\n"), "\n")
	}

	var (
		lis, lisVersion, goBin, gofmt, goproxy, module, keep string
		srcs, pkgSrcs, deps, goTypedefs, outs                multi
	)
	fl := flag.NewFlagSet("lis_emit", flag.ContinueOnError)
	fl.StringVar(&lis, "lis", "", "the lis binary")
	fl.StringVar(&lisVersion, "lis-version", "", "its version, e.g. 0.13.2; part of the typedef path")
	fl.StringVar(&goBin, "go", "", "the go binary of the SDK")
	fl.StringVar(&gofmt, "gofmt", "", "the gofmt binary of the SDK")
	fl.StringVar(&goproxy, "goproxy", "", "a GOPROXY directory holding the prelude module")
	fl.StringVar(&module, "module", "", "the project name: the Go module path of the emitted code")
	fl.Var(&srcs, "src", "a .lis file of the target's own package (repeatable)")
	fl.Var(&pkgSrcs, "pkg-src", "<package>=<file>: a .lis file of a relaxed dependency (repeatable)")
	fl.Var(&deps, "dep", "<module>=<version>=<package>=<typedef file>: a typedef dependency; an empty version means a Lisette library (repeatable)")
	fl.Var(&goTypedefs, "go-typedefs", "a directory lis_gotypedef wrote: the typedefs of a Go library and of the packages its API names (repeatable)")
	fl.Var(&outs, "out", "<path under target/>=<file>: an emitted .go file to keep (repeatable)")
	fl.StringVar(&keep, "keep", os.Getenv("LIS_EMIT_KEEP"), "leave the scratch project in this directory, for debugging")
	if err := fl.Parse(args); err != nil {
		return err
	}
	for name, v := range map[string]string{"lis": lis, "lis-version": lisVersion, "go": goBin, "gofmt": gofmt, "goproxy": goproxy, "module": module} {
		if v == "" {
			return fmt.Errorf("--%s is required", name)
		}
	}

	// The compiler runs with the scratch project as its working directory.
	for _, p := range []*string{&lis, &goBin, &gofmt, &goproxy} {
		abs, err := filepath.Abs(*p)
		if err != nil {
			return err
		}
		*p = abs
	}

	scratch := keep
	if scratch == "" {
		dir, err := os.MkdirTemp("", "lis_emit.")
		if err != nil {
			return err
		}
		scratch = dir
		defer removeAll(scratch)
	} else if err := os.MkdirAll(scratch, 0o755); err != nil {
		return err
	}
	scratch, err := filepath.EvalSymlinks(scratch)
	if err != nil {
		return err
	}
	project := filepath.Join(scratch, "project")
	home := filepath.Join(scratch, "home")
	bin := filepath.Join(scratch, "bin")

	// Sources.
	var staged []string // every staged .lis, for the import scan
	for _, src := range srcs {
		dst := filepath.Join(project, "src", filepath.Base(src))
		if err := copyFile(src, dst); err != nil {
			return err
		}
		staged = append(staged, dst)
	}
	for _, entry := range pkgSrcs {
		pkg, src, ok := strings.Cut(entry, "=")
		if !ok {
			return fmt.Errorf("--pkg-src %q: want <package>=<file>", entry)
		}
		dst := filepath.Join(project, "src", pkg, filepath.Base(src))
		if err := copyFile(src, dst); err != nil {
			return err
		}
		staged = append(staged, dst)
	}

	// Dependencies. Each is declared at a version, as a published module is:
	// lis refuses a local-path dependency in a library. A Lisette library has
	// no version and gets a placeholder; a module holds one or more packages.
	type goModule struct {
		version  string
		packages map[string]string // package path -> typedef
	}
	modules := map[string]*goModule{}

	// A Go library that Bazel built has no module: each of its packages is
	// declared as a module of its own, like a Lisette library. A package that
	// is also given by --dep, as part of a real module, stays with that one.
	declared := map[string]bool{}
	for _, entry := range deps {
		if parts := strings.SplitN(entry, "=", 4); len(parts) == 4 {
			declared[parts[2]] = true
		}
	}
	for _, dir := range goTypedefs {
		data, err := os.ReadFile(filepath.Join(dir, "manifest.txt"))
		if err != nil {
			return fmt.Errorf("--go-typedefs %s: %v", dir, err)
		}
		for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
			pkg, rel, ok := strings.Cut(line, "\t")
			if !ok {
				return fmt.Errorf("%s/manifest.txt: %q is not <package>\\t<file>", dir, line)
			}
			if declared[pkg] {
				continue // two libraries name the same package: the typedef is the same
			}
			declared[pkg] = true
			deps = append(deps, pkg+"=="+pkg+"="+filepath.Join(dir, filepath.FromSlash(rel)))
		}
	}
	for _, entry := range deps {
		parts := strings.SplitN(entry, "=", 4)
		if len(parts) != 4 {
			return fmt.Errorf("--dep %q: want <module>=<version>=<package>=<typedef file>", entry)
		}
		mod, version, pkg, typedef := parts[0], parts[1], parts[2], parts[3]
		if version == "" {
			version = placeholderVersion(mod)
		}
		if pkg != mod && !strings.HasPrefix(pkg, mod+"/") {
			return fmt.Errorf("--dep %q: %s is not a package of %s", entry, pkg, mod)
		}
		m := modules[mod]
		if m == nil {
			m = &goModule{version, map[string]string{}}
			modules[mod] = m
		} else if m.version != version {
			return fmt.Errorf("the module %s is needed at two versions, %s and %s", mod, m.version, version)
		}
		m.packages[pkg] = typedef
	}
	// The order lis iterates them in: sorted by module path.
	moduleNames := make([]string, 0, len(modules))
	for mod := range modules {
		moduleNames = append(moduleNames, mod)
	}
	sort.Strings(moduleNames)

	toml := fmt.Sprintf("[project]\nname = %q\nversion = \"0.0.0\"\n", module)
	if len(modules) > 0 {
		toml += "\n[dependencies.go]\n"
	}
	stubProxy := filepath.Join(scratch, "goproxy")
	segment := filepath.Join(project, "target", ".lisette", "typedefs", "lis@v"+lisVersion, hostSegment())
	var warmDeps []string
	for _, mod := range moduleNames {
		m := modules[mod]
		toml += fmt.Sprintf("%q = %q\n", mod, m.version)
		warmDeps = append(warmDeps, mod+" "+m.version)

		packages := make([]string, 0, len(m.packages))
		for pkg := range m.packages {
			packages = append(packages, pkg)
		}
		sort.Strings(packages)

		// What `go mod tidy` resolves the imports to: a stub module in a
		// GOPROXY directory. Its content depends on the module and package
		// paths only, never on the dependency's Go.
		if err := writeStubModule(stubProxy, mod, m.version, packages); err != nil {
			return err
		}
		// Where lis looks for the typedef of a package of a module at a
		// version. Such a typedef is keyed by the version and has no stamp.
		for _, pkg := range packages {
			dir := filepath.Join(segment, filepath.FromSlash(mod)+"@"+m.version, filepath.FromSlash(strings.TrimPrefix(strings.TrimPrefix(pkg, mod), "/")))
			if err := copyFile(m.packages[pkg], filepath.Join(dir, path.Base(pkg)+".d.lis")); err != nil {
				return err
			}
		}
	}
	if err := writeFile(filepath.Join(project, "lisette.toml"), toml); err != nil {
		return err
	}
	if len(modules) > 0 {
		// workspace.rs, warm_stamp_for: the imported dependency packages, the
		// declared dependencies and the stamp of local modules (there are
		// none). With it in place lis does not start the stock typedef
		// generator, which would need the dependency's Go and the network.
		roots, err := importedDeps(staged, func(pkg string) bool {
			for mod := range modules {
				if pkg == mod || strings.HasPrefix(pkg, mod+"/") {
					return true
				}
			}
			return false
		})
		if err != nil {
			return err
		}
		warm := strings.Join(roots, "\n") + "\n--\n" + strings.Join(warmDeps, "\n") + "\n--\n"
		if err := writeFile(filepath.Join(segment, ".warm-stamp"), warm); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(stubProxy, 0o755); err != nil {
		return err
	}

	// lis looks up `go` and `gofmt` on PATH. Nothing else is on it.
	if err := os.MkdirAll(bin, 0o755); err != nil {
		return err
	}
	if err := os.Symlink(goBin, filepath.Join(bin, "go")); err != nil {
		return err
	}
	if err := os.Symlink(gofmt, filepath.Join(bin, "gofmt")); err != nil {
		return err
	}
	if err := os.MkdirAll(home, 0o755); err != nil {
		return err
	}

	cmd := exec.Command(lis, "emit")
	cmd.Dir = project
	cmd.Env = []string{
		"HOME=" + home,
		"PATH=" + bin,
		"GOROOT=" + filepath.Dir(filepath.Dir(goBin)),
		"GOPATH=" + filepath.Join(home, "gopath"),
		"GOCACHE=" + filepath.Join(home, "gocache"),
		"GOMODCACHE=" + filepath.Join(home, "gomodcache"),
		// `go mod tidy` resolves the dependencies from the stub modules and the
		// prelude from the toolchain's directory, never from the network.
		"GOPROXY=file://" + filepath.ToSlash(stubProxy) + ",file://" + filepath.ToSlash(goproxy),
		"GOFLAGS=-mod=mod",
		"GOSUMDB=off",
		"GOTOOLCHAIN=local",
		"GOENV=off",
		"GOWORK=off",
		"NO_COLOR=1",
	}
	output, runErr := cmd.CombinedOutput()
	if runErr != nil {
		// A non-zero exit is a failure even if the .go files were written.
		return fmt.Errorf("`lis emit` failed for %s: %v\n%s", module, runErr, output)
	}
	if bytes.Contains(output, []byte("Generating typedefs")) {
		return fmt.Errorf("`lis emit` for %s started the stock typedef generator instead of using the staged typedefs; "+
			"the stamps lis_emit wrote do not match what lis %s computes\n%s", module, lisVersion, output)
	}

	// Exactly the declared files, no more: one .go per .lis is an assumption
	// the rule makes at analysis time.
	want := map[string]string{}
	for _, entry := range outs {
		rel, dst, ok := strings.Cut(entry, "=")
		if !ok {
			return fmt.Errorf("--out %q: want <path under target/>=<file>", entry)
		}
		want[rel] = dst
	}
	target := filepath.Join(project, "target")
	var extra []string
	err = filepath.WalkDir(target, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if d.Name() == ".lisette" {
				return filepath.SkipDir
			}
			return nil
		}
		rel, _ := filepath.Rel(target, p)
		rel = filepath.ToSlash(rel)
		if _, ok := want[rel]; !ok && strings.HasSuffix(rel, ".go") {
			extra = append(extra, rel)
		}
		return nil
	})
	if err != nil {
		return err
	}
	if len(extra) > 0 {
		return fmt.Errorf("`lis emit` for %s wrote Go files the rule did not declare: %s", module, strings.Join(extra, ", "))
	}
	for rel, dst := range want {
		if err := copyFile(filepath.Join(target, filepath.FromSlash(rel)), dst); err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				return fmt.Errorf("`lis emit` for %s did not write %s\n%s", module, rel, output)
			}
			return err
		}
	}
	return nil
}

// hostSegment is the compiler's Target::host().cache_segment(). lis and this
// wrapper are both built for the exec platform.
func hostSegment() string { return runtime.GOOS + "_" + runtime.GOARCH }

// goPackageName makes a valid Go package clause for the stub. `go mod tidy`
// only needs the directory to hold some package.
func goPackageName(name string) string {
	var b strings.Builder
	for _, r := range name {
		if r == '_' || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9' && b.Len() > 0) {
			b.WriteRune(r)
		} else {
			b.WriteRune('_')
		}
	}
	if b.Len() == 0 {
		return "stub"
	}
	return b.String()
}

// `import "go:example.com/geo"`, with an optional alias. A blank alias keeps
// the module referenced but needs no typedef, so lis leaves it out.
var importRe = regexp.MustCompile(`(?m)^[ \t]*import[ \t]+(?:([A-Za-z_][A-Za-z0-9_]*)[ \t]+)?"go:([^"]+)"`)

// importedDeps lists the dependency packages the sources import, sorted and
// without duplicates: the "roots" of lis's warm stamp (typedef_scan.rs).
func importedDeps(files []string, declared func(string) bool) ([]string, error) {
	seen := map[string]bool{}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		for _, m := range importRe.FindAllSubmatch(data, -1) {
			if string(m[1]) == "_" {
				continue
			}
			if pkg := string(m[2]); declared(pkg) {
				seen[pkg] = true
			}
		}
	}
	roots := make([]string, 0, len(seen))
	for pkg := range seen {
		roots = append(roots, pkg)
	}
	sort.Strings(roots)
	return roots, nil
}

// placeholderVersion is the version a dependency is declared at. Go wants the
// major version to agree with a /vN suffix of the module path.
func placeholderVersion(module string) string {
	last := path.Base(module)
	if len(last) > 1 && last[0] == 'v' && last != "v0" && last != "v1" && strings.Trim(last[1:], "0123456789") == "" {
		return last + ".0.0"
	}
	return "v0.0.0"
}

// writeStubModule adds module@version to a GOPROXY directory: a go.mod and
// an empty package per package path. `go mod tidy` only checks that each
// import resolves to a package.
func writeStubModule(proxy, module, version string, packages []string) error {
	var escaped strings.Builder // the proxy protocol spells A as !a
	for _, r := range module {
		if r >= 'A' && r <= 'Z' {
			escaped.WriteByte('!')
			r += 'a' - 'A'
		}
		escaped.WriteRune(r)
	}
	dir := filepath.Join(proxy, filepath.FromSlash(escaped.String()), "@v")
	goMod := "module " + module + "\n\ngo 1.26\n"

	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	files := [][2]string{{"go.mod", goMod}}
	for _, pkg := range packages {
		rel := strings.TrimPrefix(strings.TrimPrefix(pkg, module), "/")
		stub := "// Stands in for the package during `lis emit`; the real Go is linked later.\npackage " + goPackageName(path.Base(pkg)) + "\n"
		files = append(files, [2]string{path.Join(rel, "stub.go"), stub})
	}
	for _, file := range files {
		w, err := zw.Create(module + "@" + version + "/" + file[0])
		if err != nil {
			return err
		}
		if _, err := w.Write([]byte(file[1])); err != nil {
			return err
		}
	}
	if err := zw.Close(); err != nil {
		return err
	}
	if err := writeFile(filepath.Join(dir, version+".zip"), buf.String()); err != nil {
		return err
	}
	if err := writeFile(filepath.Join(dir, version+".mod"), goMod); err != nil {
		return err
	}
	if err := writeFile(filepath.Join(dir, version+".info"), fmt.Sprintf("{\"Version\":%q}\n", version)); err != nil {
		return err
	}
	return writeFile(filepath.Join(dir, "list"), version+"\n")
}

func writeFile(name, content string) error {
	if err := os.MkdirAll(filepath.Dir(name), 0o755); err != nil {
		return err
	}
	return os.WriteFile(name, []byte(content), 0o644)
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

// removeAll also removes the Go module cache, whose directories are read-only.
func removeAll(dir string) {
	filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err == nil && d.IsDir() {
			os.Chmod(p, 0o755)
		}
		return nil
	})
	os.RemoveAll(dir)
}
