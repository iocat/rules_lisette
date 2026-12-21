"""lis_library and lis_binary.

Per strict library, three actions:

  LisTypedef  lis_typedef over the target's own .lis files -> <name>.d.lis
  LisEmit     lis emit, behind //tools/lis_emit            -> one .go per .lis
  GoCompilePkg (rules_go) over the emitted .go files       -> the Go archive

LisEmit takes the typedefs of the dependencies and never their Go, so emits
along a dependency chain run in parallel, and a change that leaves a typedef
byte-identical re-runs no downstream emit.
"""

load("@rules_go//go:def.bzl", "GoArchive", "go_binary", "go_context", "go_rule", "new_go_info")
load(":providers.bzl", "LisGoTypedefInfo", "LisInfo", "typedef_entry")

LIS_TOOLCHAIN = Label("//lisette:toolchain_type")
GO_TOOLCHAIN = Label("@rules_go//go:toolchain")

def _go_typedef_aspect_impl(target, ctx):
    # A dependency that is Go and not Lisette: a go_library, or what Gazelle
    # writes for a Go module. Lisette targets carry their own typedefs.
    if LisInfo in target or GoArchive not in target:
        return []
    lis = ctx.toolchains[LIS_TOOLCHAIN].lis
    if not lis.lis_bindgen:
        fail("{} is a Go library, and the lis {} toolchain has no typedef generator for Go: its release was declared without bindgen_zip_sha256".format(target.label, lis.version))
    sdk = ctx.toolchains[GO_TOOLCHAIN].sdk
    archive = target[GoArchive]
    importpath = archive.data.importpath
    if not importpath:
        fail("{} has no importpath; a Lisette target imports a Go library as `import \"go:<importpath>\"`".format(target.label))

    out = ctx.actions.declare_directory(target.label.name + ".lis_typedefs")
    args = ctx.actions.args()
    args.use_param_file("@%s", use_always = True)
    args.set_param_file_format("multiline")
    args.add("--bindgen", lis.lis_bindgen)
    args.add("--go", sdk.go)
    args.add("--go-version", sdk.version)
    args.add("--lis-version", lis.version)
    args.add("--package", importpath)
    args.add("--out", out.path)

    # The generator type-checks from source: the package's Go and that of
    # every Go package it reaches.
    inputs = []
    seen = {}
    for data in [archive.data] + archive.transitive.to_list():
        if not data.importpath or data.importpath in seen:
            continue
        seen[data.importpath] = True
        for src in data.srcs:
            if src.extension == "go":
                inputs.append(src)
                args.add("--src", "{}={}".format(data.importpath, src.path))

    ctx.actions.run(
        executable = ctx.executable._lis_gotypedef,
        arguments = [args],
        inputs = depset(
            inputs + [lis.lis_bindgen, sdk.go, sdk.root_file],
            transitive = [sdk.tools, sdk.srcs, sdk.headers],
        ),
        outputs = [out],
        mnemonic = "LisGoTypedef",
        progress_message = "Writing the Lisette typedefs of %{label}",
        toolchain = LIS_TOOLCHAIN,
    )
    return [LisGoTypedefInfo(importpath = importpath, typedefs = out)]

go_typedef_aspect = aspect(
    implementation = _go_typedef_aspect_impl,
    doc = "Gives a go_library among the deps of a Lisette target its typedefs. It does not walk the go_library's own deps: one action describes the package and what its API names.",
    attr_aspects = [],
    attrs = {
        "_lis_gotypedef": attr.label(
            default = Label("//tools/lis_gotypedef"),
            executable = True,
            cfg = "exec",
        ),
    },
    toolchains = [LIS_TOOLCHAIN, GO_TOOLCHAIN],
)

def _own_sources(ctx):
    """The .lis files that form the target's package, checked for clashes."""
    srcs = []
    seen = {}
    for src in ctx.files.srcs:
        if src.basename.endswith(".test.lis"):
            continue  # `lis emit` leaves tests out; there is no lis_test yet.
        if src.basename in seen:
            fail("srcs of {} holds two files named {}: {} and {}. One target is one package, and its files are staged flat.".format(
                ctx.label,
                src.basename,
                seen[src.basename].short_path,
                src.short_path,
            ))
        seen[src.basename] = src
        srcs.append(src)
    if not srcs:
        fail("{} has no .lis sources".format(ctx.label))
    return srcs

def _package_name(importpath):
    return importpath.rsplit("/", 1)[-1]

def _collect_deps(ctx):
    """Splits deps into what the emit stages and what the Go compile links."""
    typedefs = []  # depsets of typedef_entry
    relaxed = []  # depsets of struct(package, srcs)
    archives = []  # GoArchive
    go_dirs = []  # typedef directories of the go_library deps
    go_typedefs = []  # depsets of those of the Lisette deps
    for dep in ctx.attr.deps:
        if LisInfo not in dep:
            go_dirs.append(dep[LisGoTypedefInfo].typedefs)
            archives.append(dep[GoArchive])
            continue
        info = dep[LisInfo]
        typedefs.append(info.transitive_typedefs)
        relaxed.append(info.relaxed_packages)
        go_typedefs.append(info.go_typedefs)
        if info.relaxed:
            archives.extend(info.go_archives.to_list())
        else:
            archives.append(dep[GoArchive])
    return struct(
        typedefs = depset(transitive = typedefs),
        relaxed = depset(transitive = relaxed, order = "postorder"),
        archives = archives,
        go_typedefs = depset(go_dirs, transitive = go_typedefs),
    )

def _emit(ctx, module, srcs, deps):
    """Registers the LisEmit action.

    Returns (.go files of the target's own package, {package: .go files} for
    the relaxed dependencies compiled along with it).
    """
    lis = ctx.toolchains[LIS_TOOLCHAIN].lis
    sdk = ctx.toolchains[GO_TOOLCHAIN].sdk
    gofmt = [f for f in sdk.tools.to_list() if f.basename in ("gofmt", "gofmt.exe")]
    if not gofmt:
        fail("the Go SDK has no gofmt among its tools")

    out_dir = ctx.label.name + "_/"
    args = ctx.actions.args()
    args.use_param_file("@%s", use_always = True)
    args.set_param_file_format("multiline")
    args.add("--lis", lis.lis)
    args.add("--lis-version", lis.version)
    args.add("--go", sdk.go)
    args.add("--gofmt", gofmt[0])
    args.add("--goproxy", lis.goproxy_root.dirname)
    args.add("--module", module)

    inputs = list(srcs)
    own_go = []
    for src in srcs:
        go_name = src.basename[:-len(".lis")] + ".go"
        out = ctx.actions.declare_file(out_dir + go_name)
        own_go.append(out)
        args.add("--src", src)
        args.add("--out", "{}={}".format(go_name, out.path))

    packages = {}
    for pkg in deps.relaxed.to_list():
        if pkg.package in packages:
            fail("{} reaches two relaxed libraries whose package is named {}; a consumer stages each as src/{}/".format(ctx.label, pkg.package, pkg.package))
        outs = []
        for src in pkg.srcs:
            go_name = "{}/{}.go".format(pkg.package, src.basename[:-len(".lis")])
            out = ctx.actions.declare_file(out_dir + go_name)
            outs.append(out)
            inputs.append(src)
            args.add("--pkg-src", "{}={}".format(pkg.package, src.path))
            args.add("--out", "{}={}".format(go_name, out.path))
        packages[pkg.package] = outs

    packages_seen = {}
    for dep in deps.typedefs.to_list():
        if dep.importpath in packages_seen:
            if packages_seen[dep.importpath] != dep.typedef:
                fail("{} reaches two libraries with importpath {}".format(ctx.label, dep.importpath))
            continue
        packages_seen[dep.importpath] = dep.typedef
        inputs.append(dep.typedef)
        args.add("--dep", "{}={}={}={}".format(dep.module, dep.version, dep.importpath, dep.typedef.path))

    # The typedefs of the go_library dependencies: directories, whose content
    # the wrapper reads from their manifest.
    go_typedefs = deps.go_typedefs.to_list()
    for directory in go_typedefs:
        args.add("--go-typedefs", directory.path)
    inputs.extend(go_typedefs)

    ctx.actions.run(
        executable = ctx.executable._lis_emit,
        arguments = [args],
        inputs = depset(
            inputs + [lis.lis, lis.goproxy_root, sdk.go, sdk.root_file],
            # `go mod tidy` reads the standard library's sources to tell its
            # packages from modules.
            transitive = [lis.goproxy, sdk.tools, sdk.srcs],
        ),
        outputs = own_go + [f for outs in packages.values() for f in outs],
        mnemonic = "LisEmit",
        progress_message = "Emitting Go for %{label}",
        toolchain = LIS_TOOLCHAIN,
    )
    return own_go, packages

def _go_info(ctx, importpath, own_go, packages, deps):
    """The GoInfo of the emitted package, with the relaxed sub-packages compiled."""
    lis = ctx.toolchains[LIS_TOOLCHAIN].lis
    go = go_context(
        ctx,
        importpath = importpath,
        go_context_data = ctx.attr._go_context_data,
        maybe_needs_cc_toolchain = False,
    )

    # new_go_info reads srcs, deps and the rest off an attr struct. Ours holds
    # .lis files, so it gets an empty one and the emitted files explicitly.
    archives = [lis.prelude] + deps.archives
    for package, go_files in packages.items():
        info = new_go_info(
            go,
            struct(),
            name = "{}_{}".format(ctx.label.name, package),
            importpath = "{}/{}".format(importpath, package),
            generated_srcs = go_files,
            deps = archives,
            coverage_instrumented = False,
        )
        archives = archives + [go.archive(go, info)]
    info = new_go_info(
        go,
        struct(),
        importpath = importpath,
        generated_srcs = own_go,
        deps = archives,
        coverage_instrumented = False,
    )
    return go, info

def _check_importpath(ctx):
    importpath = ctx.attr.importpath
    if not importpath or importpath.startswith("/") or importpath.endswith("/") or " " in importpath:
        fail("{}: importpath {} is not a Go module path".format(ctx.label, repr(importpath)))
    return importpath

def _lis_library_impl(ctx):
    importpath = _check_importpath(ctx)
    srcs = _own_sources(ctx)
    for src in srcs:
        if src.basename == "main.lis":
            fail("{}: a library has no main.lis ({}); use lis_binary".format(ctx.label, src.short_path))
    deps = _collect_deps(ctx)

    if ctx.attr.relaxed:
        # No actions of its own: every consumer compiles these sources as the
        # sub-package src/<package>/ of its own project.
        package = struct(package = _package_name(importpath), srcs = tuple(srcs))
        return [
            DefaultInfo(files = depset(srcs)),
            LisInfo(
                importpath = importpath,
                relaxed = True,
                typedef = None,
                transitive_typedefs = deps.typedefs,
                relaxed_packages = depset([package], transitive = [deps.relaxed], order = "postorder"),
                go_archives = depset(deps.archives),
                go_typedefs = deps.go_typedefs,
            ),
        ]

    # lis tells a Go module from a standard-library package by the dot.
    if "." not in importpath.split("/")[0]:
        fail("{}: the first segment of importpath {} needs a dot, like example.com/geo; lis takes anything else for the Go standard library".format(ctx.label, repr(importpath)))

    lis = ctx.toolchains[LIS_TOOLCHAIN].lis
    typedef = ctx.actions.declare_file(ctx.label.name + ".d.lis")
    args = ctx.actions.args()
    args.add("-o", typedef)
    args.add_all(srcs)
    ctx.actions.run(
        executable = lis.lis_typedef,
        arguments = [args],
        inputs = srcs,
        outputs = [typedef],
        mnemonic = "LisTypedef",
        progress_message = "Extracting the typedef of %{label}",
        toolchain = LIS_TOOLCHAIN,
    )

    own_go, packages = _emit(ctx, importpath, srcs, deps)
    go, info = _go_info(ctx, importpath, own_go, packages, deps)
    archive = go.archive(go, info)

    return [
        DefaultInfo(files = depset([archive.data.file, typedef])),
        OutputGroupInfo(
            typedef = depset([typedef]),
            # The typedef is made whenever the library is built, also when no
            # Lisette target consumes it: that is where an API that cannot
            # cross a typedef is refused.
            _validation = depset([typedef]),
            go_generated_srcs = depset(own_go + [f for outs in packages.values() for f in outs]),
        ),
        LisInfo(
            importpath = importpath,
            relaxed = False,
            typedef = typedef,
            transitive_typedefs = depset(
                [typedef_entry(importpath, typedef)],
                transitive = [deps.typedefs],
            ),
            relaxed_packages = depset(order = "postorder"),
            go_archives = depset(),
            # A typedef may name the types of a Go library, so what stages
            # the typedef needs theirs too.
            go_typedefs = deps.go_typedefs,
        ),
        info,
        archive,
    ]

_COMMON_ATTRS = {
    "srcs": attr.label_list(
        allow_files = [".lis"],
        mandatory = True,
        doc = "The .lis files of one package, from anywhere in the repository. They need no src/ folder and no lisette.toml. Files ending in .test.lis are left out.",
    ),
    "deps": attr.label_list(
        providers = [[LisInfo], [GoArchive]],
        aspects = [go_typedef_aspect],
        doc = "What the sources import: lis_library targets, and Go libraries (go_library, the packages of Go modules that " +
              "Gazelle's go_deps or lisette.go_module declares). A Go library is imported as `import \"go:<its importpath>\"`.",
    ),
    "_lis_emit": attr.label(
        default = "//tools/lis_emit",
        executable = True,
        cfg = "exec",
    ),
    "_go_context_data": attr.label(
        default = "@rules_go//:go_context_data",
    ),
}

lis_library = go_rule(
    implementation = _lis_library_impl,
    doc = """One Lisette package.

Strict, the default: the library gets a typedef and its own cached emit.
Consumers import it as `import "go:<importpath>"` and compile against the
typedef alone. Its public API must be able to cross a typedef; lis_typedef
refuses what cannot, naming the declaration (docs/naming.md).

Relaxed: no typedef and no actions of its own. Each consumer compiles the
library's sources along with its own, as the package `<last segment of
importpath>` of its project, and imports it as `import "<that name>"`. Any API
is allowed, but an edit rebuilds every consumer.""",
    attrs = _COMMON_ATTRS | {
        "importpath": attr.string(
            mandatory = True,
            doc = "The Go module path of the library, such as example.com/geo. Its last segment is the name consumers call it by.",
        ),
        "relaxed": attr.bool(
            default = False,
            doc = "Compile this library from source with each consumer instead of through a typedef.",
        ),
    },
    toolchains = [LIS_TOOLCHAIN],
    provides = [LisInfo],
)

def _lis_main_impl(ctx):
    importpath = _check_importpath(ctx)
    srcs = _own_sources(ctx)
    mains = [src for src in srcs if src.basename == "main.lis"]
    if len(mains) != 1:
        fail("{}: a binary needs exactly one main.lis among its srcs".format(ctx.label))
    deps = _collect_deps(ctx)
    own_go, packages = _emit(ctx, importpath, srcs, deps)
    _, info = _go_info(ctx, importpath, own_go, packages, deps)
    return [
        DefaultInfo(files = depset(own_go)),
        OutputGroupInfo(
            go_generated_srcs = depset(own_go + [f for outs in packages.values() for f in outs]),
        ),
        info,
    ]

_lis_main = go_rule(
    implementation = _lis_main_impl,
    doc = "The emitted `package main` of a lis_binary, for go_binary to embed.",
    attrs = _COMMON_ATTRS | {
        "importpath": attr.string(mandatory = True),
    },
    toolchains = [LIS_TOOLCHAIN],
)

def lis_binary(name, srcs, deps = [], importpath = None, **kwargs):
    """A Lisette program: `srcs` with exactly one main.lis, linked by go_binary.

    Args:
      name: the binary's name.
      srcs: the .lis files of the main package.
      deps: lis_library targets.
      importpath: the Go module path of the emitted main package. Only its
        relaxed dependencies see it, as the prefix of their import path.
      **kwargs: passed to go_binary (visibility, tags, testonly, ...).
    """
    if not importpath:
        importpath = "lisette.invalid/" + "/".join([s for s in [native.package_name(), name] if s])
    common = {k: kwargs[k] for k in ("testonly", "tags", "target_compatible_with") if k in kwargs}
    _lis_main(
        name = name + "_lis",
        srcs = srcs,
        deps = deps,
        importpath = importpath,
        visibility = ["//visibility:private"],
        **common
    )
    go_binary(
        name = name,
        embed = [":" + name + "_lis"],
        **kwargs
    )
