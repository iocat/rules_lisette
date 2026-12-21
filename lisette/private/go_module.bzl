"""lis_go_module: a third-party Go module for Lisette code to import.

At fetch time the repository rule downloads the module by checksum and lets
lis write the typedefs of its packages, with the stock generator (bindgen).
That is the one step that needs the Go toolchain, the module's Go and the
network together, so it happens here and never in a build action.

The repository then offers, per package, a target that gives a lis_library
the typedef (for its emit) and a go_library (for the Go compile).
"""

load(":repositories.bzl", "go_proxy_escape")

def _go_env(ctx, go_root, home, goproxy):
    return {
        "HOME": home,
        "PATH": "{}/bin:{}".format(go_root, ctx.path("tools")),
        "GOROOT": str(go_root),
        "GOPATH": home + "/gopath",
        "GOCACHE": home + "/gocache",
        "GOMODCACHE": home + "/gomodcache",
        "GOPROXY": goproxy,
        "GOTOOLCHAIN": "local",
        "GOENV": "off",
        "GOWORK": "off",
        "GOFLAGS": "-mod=mod",
        "NO_COLOR": "1",
    }

def _label_name(module, package):
    """The target of a package: the last path segment, as Gazelle names it."""
    if package == module:
        return module.rsplit("/", 1)[-1]
    return package.rsplit("/", 1)[-1]

def _bazel_package(module, package):
    return package[len(module) + 1:] if package != module else ""

def _lis_go_module_impl(ctx):
    module = ctx.attr.module
    version = ctx.attr.version
    packages = ctx.attr.packages or [module]
    for package in packages:
        if package != module and not package.startswith(module + "/"):
            fail("{} is not a package of the module {}".format(package, module))

    # The module itself, pinned by checksum.
    base = "https://proxy.golang.org/{}/@v/{}".format(go_proxy_escape(module), version)
    at_v = "proxy/{}/@v/".format(go_proxy_escape(module))
    ctx.download(url = base + ".zip", output = at_v + version + ".zip", sha256 = ctx.attr.zip_sha256)
    ctx.download(url = base + ".mod", output = at_v + version + ".mod", sha256 = ctx.attr.mod_sha256)
    ctx.file(at_v + version + ".info", '{{"Version":"{}"}}\n'.format(version))
    ctx.file(at_v + "list", version + "\n")
    ctx.extract(at_v + version + ".zip", output = "src", strip_prefix = "{}@{}".format(module, version))

    go_root = ctx.path(ctx.attr.go_sdk).dirname
    ctx.symlink(ctx.path(ctx.attr.lis), "tools/lis")
    home = str(ctx.path("scratch/home"))

    # What the packages import, to wire the go_library targets. Nothing is
    # downloaded for this: imports of other modules are reported, not fetched.
    listed = ctx.execute(
        [str(go_root) + "/bin/go", "list", "-e", "-json=ImportPath,Name,Imports", "./..."],
        working_directory = "src",
        environment = _go_env(ctx, go_root, home, "off"),
    )
    if listed.return_code != 0:
        fail("go list in {}@{} failed:\n{}".format(module, version, listed.stderr))
    go_packages = {}
    for entry in json.decode("[" + listed.stdout.replace("}\n{", "},\n{") + "]"):
        if entry.get("Name") and entry["Name"] != "main":
            go_packages[entry["ImportPath"]] = entry.get("Imports", [])
    for package in packages:
        if package not in go_packages:
            fail("{}@{} has no importable Go package {}".format(module, version, package))

    # The typedefs: a scratch project that imports the packages. `lis check`
    # generates the typedef of each import before it compiles anything.
    ctx.file("scratch/project/lisette.toml", """\
[project]
name = "example.com/bindgen"
version = "0.0.0"

[dependencies.go]
"{}" = "{}"
""".format(module, version))
    ctx.file(
        "scratch/project/src/bindgen.lis",
        "".join(['import p{} "go:{}"\n'.format(i, package) for i, package in enumerate(packages)]) +
        "\npub fn placeholder() -> int {\n  0\n}\n",
    )
    ctx.report_progress("generating Lisette typedefs for {}@{}".format(module, version))
    checked = ctx.execute(
        [str(ctx.path("tools/lis")), "check"],
        working_directory = "scratch/project",
        # The module comes from the pinned copy; the generator and what it
        # needs come from the network, verified by Go's checksum database.
        environment = _go_env(ctx, go_root, home, "file://{},https://proxy.golang.org".format(ctx.path("proxy"))),
        timeout = 1200,
    )
    if checked.return_code != 0:
        fail("lis check failed while generating typedefs for {}@{}:\n{}\n{}".format(module, version, checked.stdout, checked.stderr))

    cache = "scratch/project/target/.lisette/typedefs/lis@v{}/{}".format(ctx.attr.lis_version, ctx.attr.platform)
    typedefs = {}  # package path -> typedef file in this repository
    for package in sorted(go_packages):
        relative = _bazel_package(module, package)
        name = package.rsplit("/", 1)[-1] + ".d.lis"
        generated = ctx.path("{}/{}@{}/{}{}".format(cache, module, version, relative + "/" if relative else "", name))
        if generated.exists:
            out = "typedefs/{}{}".format(relative + "/" if relative else "", name)
            ctx.file(out, ctx.read(generated))
            typedefs[package] = out
    for package in packages:
        if package not in typedefs:
            fail("lis wrote no typedef for {} ({}@{}):\n{}\n{}".format(package, module, version, checked.stdout, checked.stderr))

    # The Go module cache is read-only; make it removable.
    ctx.execute(["chmod", "-R", "u+w", "scratch"])
    ctx.delete("scratch")
    ctx.delete("tools")

    # One BUILD file per Go package: a go_library, and beside it the target a
    # lis_library depends on when lis wrote a typedef for the package.
    typedef_entries = [
        "//:{}".format(typedefs[package])
        for package in sorted(typedefs)
    ]
    ctx.file("BUILD.bazel", "exports_files(glob([\"typedefs/**\"]))\n")
    for package, imports in go_packages.items():
        deps = []
        for imported in imports:
            if imported in go_packages:
                deps.append("//{}:{}_go".format(_bazel_package(module, imported), _label_name(module, imported)))
            elif "." in imported.split("/")[0] and package in typedefs:
                fail("{} imports {}, which is in another module. lis_go_module handles modules that need only the standard library.".format(package, imported))
        relative = _bazel_package(module, package)
        name = _label_name(module, package)
        build = """\
load("@rules_go//go:def.bzl", "go_library")
load("@rules_lisette//lisette/private:go_package.bzl", "lis_go_package")

package(default_visibility = ["//visibility:public"])

go_library(
    name = "{name}_go",
    srcs = glob(["*.go", "*.s", "*.h"], exclude = ["*_test.go"], allow_empty = True),
    importpath = "{package}",
    deps = {deps},
)
""".format(name = name, package = package, deps = repr(sorted(deps)))
        if package in typedefs:
            build += """
lis_go_package(
    name = "{name}",
    go = ":{name}_go",
    importpath = "{package}",
    module = "{module}",
    version = "{version}",
    typedef = "//:{typedef}",
    module_typedefs = {entries},
)
""".format(name = name, package = package, module = module, version = version, typedef = typedefs[package], entries = repr({
                "//:" + typedefs[p]: p
                for p in sorted(typedefs)
            }))

        # The Go sources stay where the module has them; BUILD files go beside.
        ctx.file("src/{}BUILD.bazel".format(relative + "/" if relative else ""), build)

    # //:<name> and //<relative>:<name> for the packages asked for.
    aliases = []
    for package in packages:
        relative = _bazel_package(module, package)
        aliases.append('alias(name = "{alias}", actual = "//src{sep}{relative}:{name}", visibility = ["//visibility:public"])\n'.format(
            alias = _label_name(module, package) if not relative else relative.replace("/", "_"),
            sep = "/" if relative else "",
            relative = relative,
            name = _label_name(module, package),
        ))
    ctx.file("BUILD.bazel", "exports_files(glob([\"typedefs/**\"]))\n\n" + "".join(aliases))

lis_go_module = repository_rule(
    implementation = _lis_go_module_impl,
    doc = "A Go module with Lisette typedefs for its packages, generated when the repository is fetched.",
    attrs = {
        "module": attr.string(mandatory = True, doc = "The module path, such as github.com/google/uuid."),
        "version": attr.string(mandatory = True, doc = "The version, such as v1.6.0."),
        "zip_sha256": attr.string(mandatory = True, doc = "SHA-256 of the module zip as proxy.golang.org serves it."),
        "mod_sha256": attr.string(mandatory = True, doc = "SHA-256 of the module's go.mod as proxy.golang.org serves it."),
        "packages": attr.string_list(doc = "The packages Lisette code imports. Default: the module's root package."),
        "lis": attr.label(mandatory = True, allow_single_file = True, doc = "The lis binary for the host."),
        "lis_version": attr.string(mandatory = True),
        "platform": attr.string(mandatory = True, doc = "The host as lis names it: <goos>_<goarch>."),
        "go_sdk": attr.label(mandatory = True, allow_single_file = True, doc = "A file at the root of a Go SDK for the host."),
    },
)
