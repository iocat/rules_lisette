"""Repository rules behind the Lisette toolchain.

Fetching may use the network; no build action does.
"""

load(":versions.bzl", "PLATFORM_CONSTRAINTS")

PRELUDE_MODULE = "github.com/ivov/lisette/prelude"

def go_proxy_escape(module):
    """A module path as the GOPROXY protocol spells it: A becomes !a."""
    return "".join(["!" + c.lower() if c.isupper() else c for c in module.elems()])

def _lis_release_impl(ctx):
    ctx.download_and_extract(
        url = ctx.attr.url,
        sha256 = ctx.attr.sha256,
        strip_prefix = ctx.attr.strip_prefix,
    )
    if not ctx.path("lis").exists:
        fail("{} holds no `lis` under {}/".format(ctx.attr.url, ctx.attr.strip_prefix))
    ctx.file("BUILD.bazel", 'exports_files(["lis"])\n')

lis_release = repository_rule(
    implementation = _lis_release_impl,
    doc = "The `lis` binary of one release for one platform: an archive, checked against its SHA-256.",
    attrs = {
        "url": attr.string(mandatory = True),
        "sha256": attr.string(mandatory = True),
        "strip_prefix": attr.string(),
    },
)

def _lis_prelude_impl(ctx):
    version = ctx.attr.version
    base = "{}/{}/@v/v{}".format(ctx.attr.goproxy.rstrip("/"), PRELUDE_MODULE, version)

    # proxy/ is a GOPROXY directory: `go mod tidy` inside `lis emit` resolves
    # the prelude from it with no network.
    at_v = "proxy/{}/@v/".format(PRELUDE_MODULE)
    ctx.download(url = base + ".zip", output = at_v + "v{}.zip".format(version), sha256 = ctx.attr.zip_sha256)
    ctx.download(url = base + ".mod", output = at_v + "v{}.mod".format(version), sha256 = ctx.attr.mod_sha256)
    ctx.file(at_v + "v{}.info".format(version), '{{"Version":"v{}"}}\n'.format(version))
    ctx.file(at_v + "list", "v{}\n".format(version))
    ctx.file("proxy/ROOT", "")

    # src/ is the same module unpacked, for the Go compile of emitted code.
    ctx.extract(at_v + "v{}.zip".format(version), output = "src", strip_prefix = "{}@v{}".format(PRELUDE_MODULE, version))
    ctx.file("BUILD.bazel", """\
load("@rules_go//go:def.bzl", "go_library")

package(default_visibility = ["//visibility:public"])

filegroup(
    name = "goproxy",
    srcs = glob(["proxy/**"]),
)

exports_files(["proxy/ROOT"])

go_library(
    name = "prelude",
    srcs = glob(["src/*.go"], exclude = ["src/*_test.go"]),
    importpath = "{module}",
)

go_library(
    name = "testkit",
    srcs = glob(["src/testkit/*.go"], exclude = ["src/testkit/*_test.go"]),
    importpath = "{module}/testkit",
    deps = [":prelude"],
)
""".format(module = PRELUDE_MODULE))

lis_prelude = repository_rule(
    implementation = _lis_prelude_impl,
    doc = "The prelude Go module that emitted code imports, as a GOPROXY directory and as a go_library.",
    attrs = {
        "version": attr.string(mandatory = True),
        "zip_sha256": attr.string(mandatory = True),
        "mod_sha256": attr.string(mandatory = True),
        "goproxy": attr.string(mandatory = True),
    },
)

def _lis_typedef_host_impl(ctx):
    cargo = ctx.which("cargo")
    if not cargo:
        fail("cargo is not on PATH. lis_typedef is built with the host's Rust toolchain when the toolchain is fetched.")
    manifest = ctx.path(ctx.attr.manifest)
    for src in ctx.attr.srcs:
        ctx.watch(ctx.path(src))
    ctx.report_progress("cargo build of lis_typedef")
    result = ctx.execute(
        [
            cargo,
            "build",
            "--release",
            "--locked",
            "--manifest-path",
            str(manifest),
            "--target-dir",
            "target",
        ],
        timeout = 1800,
        quiet = False,
    )
    if result.return_code != 0:
        fail("cargo build of lis_typedef failed:\n" + result.stderr)
    binary = "lis_typedef.exe" if "windows" in ctx.os.name else "lis_typedef"
    ctx.execute(["cp", "target/release/" + binary, binary])
    ctx.delete("target")
    ctx.file("BUILD.bazel", 'exports_files(["{}"])\n'.format(binary))

lis_typedef_host = repository_rule(
    implementation = _lis_typedef_host_impl,
    doc = "Builds //tools/lis_typedef for the host with the cargo on PATH.",
    attrs = {
        "manifest": attr.label(mandatory = True, allow_single_file = True),
        "srcs": attr.label_list(allow_files = True),
    },
    environ = ["PATH", "CARGO_HOME", "RUSTUP_HOME", "RUSTUP_TOOLCHAIN"],
)

BINDGEN_MODULE = "github.com/ivov/lisette/bindgen"

def _lis_bindgen_host_impl(ctx):
    version = ctx.attr.version
    proxy = ctx.attr.goproxy.rstrip("/")
    ctx.download_and_extract(
        url = "{}/{}/@v/v{}.zip".format(proxy, BINDGEN_MODULE, version),
        sha256 = ctx.attr.zip_sha256,
        type = "zip",
        output = "src",
        strip_prefix = "{}@v{}".format(BINDGEN_MODULE, version),
    )
    go_root = ctx.path(ctx.attr.go_sdk).dirname
    home = str(ctx.path("scratch"))
    binary = "lis_bindgen.exe" if "windows" in ctx.os.name else "lis_bindgen"
    ctx.report_progress("go build of Lisette's typedef generator")

    # What the generator imports comes from the Go module proxy, held to the
    # go.sum that is part of the checked archive.
    result = ctx.execute(
        [str(go_root) + "/bin/go", "build", "-trimpath", "-o", str(ctx.path(binary)), "."],
        working_directory = "src",
        environment = {
            "HOME": home,
            "PATH": str(go_root) + "/bin",
            "GOROOT": str(go_root),
            "GOPATH": home + "/gopath",
            "GOCACHE": home + "/gocache",
            "GOMODCACHE": home + "/gomodcache",
            "GOPROXY": proxy,
            "GOFLAGS": "-mod=readonly",
            "GOSUMDB": "off",
            "GOTOOLCHAIN": "local",
            "GOENV": "off",
            "GOWORK": "off",
            "CGO_ENABLED": "0",
        },
        timeout = 1800,
    )
    if result.return_code != 0:
        fail("go build of {}@v{} failed:\n{}".format(BINDGEN_MODULE, version, result.stderr))

    # The Go module cache is read-only; make it removable.
    ctx.execute(["chmod", "-R", "u+w", "scratch"])
    ctx.delete("scratch")
    ctx.delete("src")
    ctx.file("BUILD.bazel", 'exports_files(["{}"])\n'.format(binary))

lis_bindgen_host = repository_rule(
    implementation = _lis_bindgen_host_impl,
    doc = "Builds Lisette's typedef generator for Go packages, the bindgen module of one lis version, for the host.",
    attrs = {
        "version": attr.string(mandatory = True),
        "zip_sha256": attr.string(mandatory = True),
        "goproxy": attr.string(mandatory = True),
        "go_sdk": attr.label(mandatory = True, doc = "A file at the top of a Go SDK for the host."),
    },
)

def _lis_toolchains_impl(ctx):
    version = ctx.attr.version
    build = ['load("@rules_lisette//lisette:toolchain.bzl", "lis_toolchain")\n']
    for platform, lis in sorted(ctx.attr.lis.items()):
        build.append("""
lis_toolchain(
    name = "lis_{platform}",
    version = "{version}",
    note = {note},
    lis = "{lis}",
    lis_typedef = "@lis_typedef_host//:lis_typedef",
    lis_bindgen = {lis_bindgen},
    goproxy = "@lis_prelude//:goproxy",
    goproxy_root = "@lis_prelude//:proxy/ROOT",
    prelude = "@lis_prelude//:prelude",
)

toolchain(
    name = "{platform}",
    exec_compatible_with = {constraints},
    toolchain = ":lis_{platform}",
    toolchain_type = "@rules_lisette//lisette:toolchain_type",
)
""".format(
            platform = platform,
            version = version,
            lis = lis,
            note = repr(ctx.attr.note),
            lis_bindgen = repr(ctx.attr.lis_bindgen) if ctx.attr.lis_bindgen else "None",
            constraints = repr(PLATFORM_CONSTRAINTS[platform]),
        ))
    ctx.file("BUILD.bazel", "".join(build))

lis_toolchains = repository_rule(
    implementation = _lis_toolchains_impl,
    doc = "One toolchain per platform the picked release has a compiler for. Only the one that matches is fetched.",
    attrs = {
        "version": attr.string(mandatory = True),
        "lis": attr.string_dict(mandatory = True, doc = "platform -> the label of its lis binary"),
        "note": attr.string(doc = "What to tell a build that uses the toolchain: its compiler and lis_typedef's parser differ."),
        "lis_bindgen": attr.string(doc = "The label of the typedef generator for Go packages, if the release has one."),
    },
)
