// lis_gotypedef writes the Lisette typedefs of a Go package that Bazel built:
// a go_library of the repository or of a Go module.
//
// The typedefs come from Lisette's own generator, the bindgen module that
// `lis` runs when a project imports `go:<package>`. The generator type-checks
// Go from source through `go list`, which wants modules, and a go_library has
// none. So each Go package the target reaches is staged as a module of its
// own, at a placeholder version, in a GOPROXY directory: nested module paths
// are legal, and an import resolves to the longest one. A scratch module
// requires them all, and the generator runs there with no network.
//
// The output directory holds <package path>/<last segment>.d.lis for the
// package asked for and for every package its API names, and manifest.txt
// with one "<package path>\t<file>" line each, sorted. lis_emit stages them.
package main

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strings"
)

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(v string) error { *m = append(*m, v); return nil }

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "lis_gotypedef:", err)
		os.Exit(1)
	}
}

// The manifest `bindgen pkgs` prints.
type manifest struct {
	Ok []struct {
		Package string `json:"package"`
		Content string `json:"content"`
		Stubbed bool   `json:"stubbed"`
	} `json:"ok"`
	Errors []struct {
		Package string `json:"package"`
		Kind    string `json:"kind"`
		Message string `json:"message"`
	} `json:"errors"`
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
		bindgen, goBin, goVersion, lisVersion, pkg, out, keep string
		srcs                                                  multi
	)
	fl := flag.NewFlagSet("lis_gotypedef", flag.ContinueOnError)
	fl.StringVar(&bindgen, "bindgen", "", "the bindgen binary of the lis version")
	fl.StringVar(&goBin, "go", "", "the go binary of the SDK")
	fl.StringVar(&goVersion, "go-version", "", "the SDK's version, such as 1.26.4: the language version the packages are checked at")
	fl.StringVar(&lisVersion, "lis-version", "", "the lis version, written in the typedefs' headers")
	fl.StringVar(&pkg, "package", "", "the import path of the package to describe")
	fl.Var(&srcs, "src", "<import path>=<file>: a Go source of the package or of a package it reaches (repeatable)")
	fl.StringVar(&out, "out", "", "the directory to write")
	fl.StringVar(&keep, "keep", os.Getenv("LIS_GOTYPEDEF_KEEP"), "leave the scratch module in this directory, for debugging")
	if err := fl.Parse(args); err != nil {
		return err
	}
	for name, v := range map[string]string{"bindgen": bindgen, "go": goBin, "go-version": goVersion, "lis-version": lisVersion, "package": pkg, "out": out} {
		if v == "" {
			return fmt.Errorf("--%s is required", name)
		}
	}
	for _, p := range []*string{&bindgen, &goBin} {
		abs, err := filepath.Abs(*p)
		if err != nil {
			return err
		}
		*p = abs
	}

	scratch := keep
	if scratch == "" {
		dir, err := os.MkdirTemp("", "lis_gotypedef.")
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

	// One module per package.
	packages := map[string][]string{} // import path -> files
	for _, entry := range srcs {
		importpath, file, ok := strings.Cut(entry, "=")
		if !ok || importpath == "" {
			return fmt.Errorf("--src %q: want <import path>=<file>", entry)
		}
		packages[importpath] = append(packages[importpath], file)
	}
	if len(packages[pkg]) == 0 {
		return fmt.Errorf("%s has no Go sources among --src", pkg)
	}
	paths := make([]string, 0, len(packages))
	for importpath := range packages {
		paths = append(paths, importpath)
	}
	sort.Strings(paths)

	proxy := filepath.Join(scratch, "goproxy")
	goMod := "module lisette.invalid/gotypedef\n\ngo " + goVersion + "\n\nrequire (\n"
	for _, importpath := range paths {
		version := placeholderVersion(importpath)
		if err := writeModule(proxy, importpath, version, goVersion, packages[importpath]); err != nil {
			return err
		}
		goMod += "\t" + importpath + " " + version + "\n"
	}
	goMod += ")\n"
	project := filepath.Join(scratch, "project")
	if err := writeFile(filepath.Join(project, "go.mod"), []byte(goMod)); err != nil {
		return err
	}

	// bindgen loads the packages with `go list`, found on PATH.
	home := filepath.Join(scratch, "home")
	bin := filepath.Join(scratch, "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		return err
	}
	if err := os.Symlink(goBin, filepath.Join(bin, "go")); err != nil && !os.IsExist(err) {
		return err
	}
	if err := os.MkdirAll(home, 0o755); err != nil {
		return err
	}
	// -transitive: also the packages whose types the API names, which a
	// consumer's emit needs as well.
	cmd := exec.Command(bindgen, "pkgs", "-transitive", "-version", lisVersion)
	cmd.Dir = project
	cmd.Stdin = strings.NewReader(pkg + "\n")
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	cmd.Env = []string{
		"HOME=" + home,
		"PATH=" + bin,
		"GOROOT=" + filepath.Dir(filepath.Dir(goBin)),
		"GOPATH=" + filepath.Join(home, "gopath"),
		"GOCACHE=" + filepath.Join(home, "gocache"),
		"GOMODCACHE=" + filepath.Join(home, "gomodcache"),
		"GOPROXY=file://" + filepath.ToSlash(proxy),
		"GOFLAGS=-mod=mod",
		"GOSUMDB=off",
		"GOTOOLCHAIN=local",
		"GOENV=off",
		"GOWORK=off",
		"NO_COLOR=1",
	}
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("bindgen failed for %s: %v\n%s", pkg, err, stderr.String())
	}
	var m manifest
	if err := json.Unmarshal(stdout.Bytes(), &m); err != nil {
		return fmt.Errorf("bindgen printed no manifest for %s: %v\n%s\n%s", pkg, err, stdout.String(), stderr.String())
	}
	if len(m.Errors) > 0 {
		var lines []string
		for _, e := range m.Errors {
			lines = append(lines, fmt.Sprintf("  %s: %s: %s", e.Package, e.Kind, strings.TrimSpace(e.Message)))
		}
		return fmt.Errorf("bindgen could not describe %s:\n%s", pkg, strings.Join(lines, "\n"))
	}

	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	var lines []string
	found := false
	for _, ok := range m.Ok {
		if ok.Package == pkg {
			found = true
			if ok.Stubbed {
				// A stub declares nothing: every use of the package would
				// fail downstream with a less direct message.
				return fmt.Errorf("%s does not type-check from its sources as Bazel has them, so bindgen wrote an empty typedef:\n%s\n%s",
					pkg, ok.Content, stderr.String())
			}
		}
		rel := path.Join(ok.Package, path.Base(ok.Package)+".d.lis")
		if err := writeFile(filepath.Join(out, filepath.FromSlash(rel)), []byte(ok.Content)); err != nil {
			return err
		}
		lines = append(lines, ok.Package+"\t"+rel)
	}
	if !found {
		return fmt.Errorf("bindgen wrote no typedef for %s\n%s", pkg, stderr.String())
	}
	sort.Strings(lines)
	return writeFile(filepath.Join(out, "manifest.txt"), []byte(strings.Join(lines, "\n")+"\n"))
}

// placeholderVersion is the version a package's module is staged at. Go wants
// the major version to agree with a /vN suffix of the module path.
func placeholderVersion(module string) string {
	last := path.Base(module)
	if len(last) > 1 && last[0] == 'v' && last != "v0" && last != "v1" && strings.Trim(last[1:], "0123456789") == "" {
		return last + ".0.0"
	}
	return "v0.0.0"
}

// writeModule adds a module that holds one package, the files given, to a
// GOPROXY directory.
func writeModule(proxy, module, version, goVersion string, files []string) error {
	var escaped strings.Builder // the proxy protocol spells A as !a
	for _, r := range module {
		if r >= 'A' && r <= 'Z' {
			escaped.WriteByte('!')
			r += 'a' - 'A'
		}
		escaped.WriteRune(r)
	}
	dir := filepath.Join(proxy, filepath.FromSlash(escaped.String()), "@v")
	goMod := []byte("module " + module + "\n\ngo " + goVersion + "\n")

	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	add := func(name string, content []byte) error {
		w, err := zw.Create(module + "@" + version + "/" + name)
		if err != nil {
			return err
		}
		_, err = w.Write(content)
		return err
	}
	if err := add("go.mod", goMod); err != nil {
		return err
	}
	seen := map[string]string{}
	sort.Strings(files)
	for _, file := range files {
		name := filepath.Base(file)
		if other, ok := seen[name]; ok {
			return fmt.Errorf("%s has two sources named %s: %s and %s", module, name, other, file)
		}
		seen[name] = file
		content, err := os.ReadFile(file)
		if err != nil {
			return err
		}
		if err := add(name, content); err != nil {
			return err
		}
	}
	if err := zw.Close(); err != nil {
		return err
	}
	if err := writeFile(filepath.Join(dir, version+".zip"), buf.Bytes()); err != nil {
		return err
	}
	if err := writeFile(filepath.Join(dir, version+".mod"), goMod); err != nil {
		return err
	}
	if err := writeFile(filepath.Join(dir, version+".info"), []byte(fmt.Sprintf("{\"Version\":%q}\n", version))); err != nil {
		return err
	}
	return writeFile(filepath.Join(dir, "list"), []byte(version+"\n"))
}

func writeFile(name string, content []byte) error {
	if err := os.MkdirAll(filepath.Dir(name), 0o755); err != nil {
		return err
	}
	return os.WriteFile(name, content, 0o644)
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
