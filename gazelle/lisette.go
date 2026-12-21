// Package gazelle is a Gazelle language extension for Lisette: it writes and
// updates lis_library and lis_binary targets, one per directory, and fills
// their deps from what the sources import.
//
// The imports are read by the compiler's own parser, through
// `lis_typedef --imports`, never by scanning the text.
//
//	# gazelle:lis_prefix example.com/repo
//
// sets the import path of the libraries below the directory of the BUILD
// file it is written in: a library in <that directory>/a/b gets
// example.com/repo/a/b. An importpath that is already on a rule is kept.
//
// An import resolves, in this order, to
//
//   - what a `# gazelle:resolve lisette <import> <label>` directive says,
//     with the import spelled as in the source (go:example.com/x, or a bare
//     name);
//   - nothing, for a package of the Go standard library;
//   - the lis_library with that importpath;
//   - the go_library of the repository with that importpath;
//   - the package of a Go module that the repository's go.mod requires, by
//     the names Gazelle's go_deps gives them (@com_github_google_uuid//:uuid).
//
// A bare import, `import "loose"`, resolves to the relaxed lis_library whose
// importpath ends in that name.
package gazelle

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"

	"github.com/bazelbuild/bazel-gazelle/config"
	"github.com/bazelbuild/bazel-gazelle/label"
	"github.com/bazelbuild/bazel-gazelle/language"
	"github.com/bazelbuild/bazel-gazelle/repo"
	"github.com/bazelbuild/bazel-gazelle/resolve"
	"github.com/bazelbuild/bazel-gazelle/rule"
	"github.com/bazelbuild/rules_go/go/runfiles"
)

const (
	langName        = "lisette"
	prefixDirective = "lis_prefix"
	rulesModule     = "rules_lisette"
	defsFile        = "//lisette:defs.bzl"
	relaxedPrefix   = "relaxed:" // the index key of a relaxed library: relaxed:<name>
)

// Set by the BUILD file: where lis_typedef is among the runfiles.
var lisTypedefRlocation string

type lisConfig struct {
	// The import path of the directory prefixRel, or "" when no lis_prefix
	// directive applies.
	prefix, prefixRel string
	// --lis_typedef, or "" to look among the runfiles.
	lisTypedef string
}

func configOf(c *config.Config) *lisConfig {
	if lc, ok := c.Exts[langName].(*lisConfig); ok {
		return lc
	}
	return &lisConfig{}
}

type lang struct {
	language.BaseLang

	toolOnce sync.Once
	tool     string
	toolErr  error

	modOnce sync.Once
	modules []string // the module paths the repository's go.mod requires
}

// NewLanguage is what gazelle_binary calls.
func NewLanguage() language.Language { return &lang{} }

func (*lang) Name() string { return langName }

func (*lang) RegisterFlags(fs *flag.FlagSet, cmd string, c *config.Config) {
	lc := &lisConfig{}
	c.Exts[langName] = lc
	fs.StringVar(&lc.lisTypedef, "lis_typedef", os.Getenv("LIS_TYPEDEF"), "the lis_typedef binary that reads the imports (default: the one built with this extension)")
}

func (*lang) KnownDirectives() []string { return []string{prefixDirective} }

func (*lang) Configure(c *config.Config, rel string, f *rule.File) {
	if f == nil {
		return
	}
	for _, d := range f.Directives {
		if d.Key != prefixDirective {
			continue
		}
		lc := *configOf(c) // a directive applies to its directory and below
		lc.prefix, lc.prefixRel = strings.Trim(strings.TrimSpace(d.Value), "/"), rel
		c.Exts[langName] = &lc
	}
}

var kinds = map[string]rule.KindInfo{
	"lis_library": {
		NonEmptyAttrs:  map[string]bool{"srcs": true},
		MergeableAttrs: map[string]bool{"srcs": true},
		ResolveAttrs:   map[string]bool{"deps": true},
	},
	"lis_binary": {
		NonEmptyAttrs:  map[string]bool{"srcs": true},
		MergeableAttrs: map[string]bool{"srcs": true},
		ResolveAttrs:   map[string]bool{"deps": true},
	},
}

func (*lang) Kinds() map[string]rule.KindInfo { return kinds }

func (*lang) Loads() []rule.LoadInfo {
	return []rule.LoadInfo{{Name: "@" + rulesModule + defsFile, Symbols: []string{"lis_binary", "lis_library"}}}
}

// ApparentLoads spells the load with the name the repository gave the module.
func (*lang) ApparentLoads(moduleToApparentName func(string) string) []rule.LoadInfo {
	name := moduleToApparentName(rulesModule)
	if name == "" {
		name = rulesModule
	}
	return []rule.LoadInfo{{Name: "@" + name + defsFile, Symbols: []string{"lis_binary", "lis_library"}}}
}

// sources are the files of a directory that form its Lisette package.
// Typedefs are not sources, and tests are not part of the emitted package.
func sources(files []string) []string {
	var srcs []string
	for _, f := range files {
		if strings.HasSuffix(f, ".lis") && !strings.HasSuffix(f, ".d.lis") && !strings.HasSuffix(f, ".test.lis") {
			srcs = append(srcs, f)
		}
	}
	sort.Strings(srcs)
	return srcs
}

func (l *lang) GenerateRules(args language.GenerateArgs) language.GenerateResult {
	var res language.GenerateResult
	var existing []*rule.Rule
	if args.File != nil {
		for _, r := range args.File.Rules {
			if _, ok := kinds[r.Kind()]; ok {
				existing = append(existing, r)
			}
		}
	}

	srcs := sources(args.RegularFiles)
	if len(srcs) == 0 {
		// A rule with no source left in its directory is removed, unless it
		// is marked `# keep`: the srcs of a hand-written target may sit in
		// other directories.
		for _, r := range existing {
			res.Empty = append(res.Empty, rule.NewRule(r.Kind(), r.Name()))
		}
		return res
	}

	kind := "lis_library"
	for _, src := range srcs {
		if src == "main.lis" {
			kind = "lis_binary"
		}
	}
	// One directory is one package: the rule already there keeps its name.
	name := path.Base(args.Rel)
	if args.Rel == "" {
		name = filepath.Base(args.Config.RepoRoot)
	}
	var old *rule.Rule
	for _, r := range existing {
		if r.Kind() == kind {
			old = r
			name = r.Name()
			break
		}
	}
	for _, r := range existing {
		if r != old {
			res.Empty = append(res.Empty, rule.NewRule(r.Kind(), r.Name()))
		}
	}

	paths := make([]string, len(srcs))
	for i, src := range srcs {
		paths[i] = filepath.Join(args.Dir, src)
	}
	imports, err := l.readImports(args.Config, paths)
	if err != nil {
		// What the sources import is not known, so the rule is left as it
		// is; deps written from half the truth would drop real ones.
		log.Printf("%s: %v; its Lisette target is left alone", relOrRoot(args.Rel), err)
		res.Empty = nil
		return res
	}

	r := rule.NewRule(kind, name)
	r.SetAttr("srcs", srcs)
	if kind == "lis_library" {
		if old == nil || old.AttrString("importpath") == "" {
			lc := configOf(args.Config)
			if lc.prefix == "" {
				log.Printf("%s: no importpath for the new lis_library: write `# gazelle:%s <import path>` in a BUILD file at or above it", relOrRoot(args.Rel), prefixDirective)
				res.Empty = nil
				return res
			}
			r.SetAttr("importpath", path.Join(lc.prefix, strings.TrimPrefix(strings.TrimPrefix(args.Rel, lc.prefixRel), "/")))
		}
		if old == nil {
			r.SetAttr("visibility", []string{"//visibility:public"})
		}
	}
	res.Gen = append(res.Gen, r)
	res.Imports = append(res.Imports, imports)
	return res
}

func relOrRoot(rel string) string {
	if rel == "" {
		return "//"
	}
	return "//" + rel
}

// readImports runs `lis_typedef --imports` and returns the imports of the
// files, sorted, each once.
func (l *lang) readImports(c *config.Config, files []string) ([]string, error) {
	l.toolOnce.Do(func() {
		if t := configOf(c).lisTypedef; t != "" {
			l.tool = t
			return
		}
		if lisTypedefRlocation == "" {
			l.toolErr = errors.New("no lis_typedef: pass -lis_typedef=<path>")
			return
		}
		l.tool, l.toolErr = runfiles.Rlocation(lisTypedefRlocation)
	})
	if l.toolErr != nil {
		return nil, l.toolErr
	}
	cmd := exec.Command(l.tool, append([]string{"--imports", "--"}, files...)...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("the sources do not parse: %s", strings.TrimSpace(stderr.String()))
	}
	seen := map[string]bool{}
	var imports []string
	for _, line := range strings.Split(strings.TrimSpace(stdout.String()), "\n") {
		if _, imp, ok := strings.Cut(line, "\t"); ok && !seen[imp] {
			seen[imp] = true
			imports = append(imports, imp)
		}
	}
	sort.Strings(imports)
	return imports, nil
}

// Imports says what a rule can be imported as: a strict library by its
// import path, a relaxed one by its bare name.
func (*lang) Imports(c *config.Config, r *rule.Rule, f *rule.File) []resolve.ImportSpec {
	if r.Kind() != "lis_library" {
		return nil
	}
	importpath := r.AttrString("importpath")
	if importpath == "" {
		return nil
	}
	if isTrue(r.Attr("relaxed")) {
		return []resolve.ImportSpec{{Lang: langName, Imp: relaxedPrefix + path.Base(importpath)}}
	}
	return []resolve.ImportSpec{{Lang: langName, Imp: importpath}}
}

// isTrue reports whether an attribute's value is the identifier True. The
// expression types live in buildtools, which this package does not otherwise
// need, so the name is read by reflection.
func isTrue(expr interface{}) bool {
	v := reflect.ValueOf(expr)
	if !v.IsValid() || v.Kind() != reflect.Ptr || v.IsNil() || v.Elem().Kind() != reflect.Struct {
		return false
	}
	name := v.Elem().FieldByName("Name")
	return name.IsValid() && name.Kind() == reflect.String && name.String() == "True"
}

func (l *lang) Resolve(c *config.Config, ix *resolve.RuleIndex, rc *repo.RemoteCache, r *rule.Rule, imports interface{}, from label.Label) {
	imps, _ := imports.([]string)
	seen := map[string]bool{}
	var deps []string
	for _, imp := range imps {
		dep, ok := l.resolveImport(c, ix, imp, from)
		if !ok {
			log.Printf("%s: nothing provides the import %q; if a target does, name it with `# gazelle:resolve %s %s <label>`", from, imp, langName, imp)
			continue
		}
		if dep == label.NoLabel || dep.Equal(from) {
			continue
		}
		s := dep.Rel(from.Repo, from.Pkg).String()
		if !seen[s] {
			seen[s] = true
			deps = append(deps, s)
		}
	}
	sort.Strings(deps)
	if len(deps) == 0 {
		r.DelAttr("deps")
		return
	}
	r.SetAttr("deps", deps)
}

// resolveImport returns the target an import needs. NoLabel with true means
// it needs none.
func (l *lang) resolveImport(c *config.Config, ix *resolve.RuleIndex, imp string, from label.Label) (label.Label, bool) {
	if dep, ok := resolve.FindRuleWithOverride(c, resolve.ImportSpec{Lang: langName, Imp: imp}, langName); ok {
		return dep, true
	}
	goPath, isGo := strings.CutPrefix(imp, "go:")
	if !isGo {
		return first(ix.FindRulesByImportWithConfig(c, resolve.ImportSpec{Lang: langName, Imp: relaxedPrefix + imp}, langName), from)
	}
	// lis tells the standard library from a module by the dot.
	if !strings.Contains(strings.SplitN(goPath, "/", 2)[0], ".") {
		return label.NoLabel, true
	}
	if dep, ok := first(ix.FindRulesByImportWithConfig(c, resolve.ImportSpec{Lang: langName, Imp: goPath}, langName), from); ok {
		return dep, true
	}
	if dep, ok := first(ix.FindRulesByImportWithConfig(c, resolve.ImportSpec{Lang: "go", Imp: goPath}, "go"), from); ok {
		return dep, true
	}
	return l.externalGo(c, goPath)
}

func first(found []resolve.FindResult, from label.Label) (label.Label, bool) {
	if len(found) == 0 {
		return label.NoLabel, false
	}
	// Two targets with one import path: the one that is not the rule itself.
	for _, f := range found {
		if !f.Label.Equal(from) {
			return f.Label, true
		}
	}
	return found[0].Label, true
}

// externalGo names the target of a package of a Go module the repository's
// go.mod requires, as Gazelle's go_deps lays such a module out.
func (l *lang) externalGo(c *config.Config, goPath string) (label.Label, bool) {
	l.modOnce.Do(func() { l.modules = requiredModules(filepath.Join(c.RepoRoot, "go.mod")) })
	best := ""
	for _, m := range l.modules {
		if (goPath == m || strings.HasPrefix(goPath, m+"/")) && len(m) > len(best) {
			best = m
		}
	}
	if best == "" {
		return label.NoLabel, false
	}
	return label.New(label.ImportPathToBazelRepoName(best), strings.TrimPrefix(strings.TrimPrefix(goPath, best), "/"), goLibraryName(goPath)), true
}

// goLibraryName is the name Gazelle gives the go_library of an import path:
// the last segment, or the one before a major-version segment.
func goLibraryName(importpath string) string {
	parts := strings.Split(importpath, "/")
	name := parts[len(parts)-1]
	if len(parts) > 1 && len(name) > 1 && name[0] == 'v' && strings.Trim(name[1:], "0123456789") == "" {
		name = parts[len(parts)-2]
	}
	return strings.NewReplacer(".", "_").Replace(name)
}

// requiredModules reads the module paths of the require directives of a
// go.mod. A missing file is no modules.
func requiredModules(goMod string) []string {
	data, err := os.ReadFile(goMod)
	if err != nil {
		return nil
	}
	var modules []string
	inBlock := false
	for _, line := range strings.Split(string(data), "\n") {
		if i := strings.Index(line, "//"); i >= 0 {
			line = line[:i]
		}
		fields := strings.Fields(line)
		switch {
		case len(fields) == 0:
		case inBlock && fields[0] == ")":
			inBlock = false
		case inBlock && len(fields) >= 2:
			modules = append(modules, fields[0])
		case fields[0] == "require" && len(fields) == 2 && fields[1] == "(":
			inBlock = true
		case fields[0] == "require" && len(fields) >= 3:
			modules = append(modules, fields[1])
		}
	}
	return modules
}
