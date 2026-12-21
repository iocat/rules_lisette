"""Repository rules behind the Lisette toolchain.

Fetching may use the network; no build action does.
"""

load(":versions.bzl", "LIS_VERSIONS", "PLATFORM_CONSTRAINTS")

PRELUDE_MODULE = "github.com/ivov/lisette/prelude"

def go_proxy_escape(module):
    """A module path as the GOPROXY protocol spells it: A becomes !a."""
    return "".join(["!" + c.lower() if c.isupper() else c for c in module.elems()])

def _lis_release_impl(ctx):
    triple, sha256 = LIS_VERSIONS[ctx.attr.version].platforms[ctx.attr.platform]
    ctx.download_and_extract(
        url = "https://github.com/ivov/lisette/releases/download/lisette-v{v}/lisette-{t}.tar.xz".format(v = ctx.attr.version, t = triple),
        sha256 = sha256,
        strip_prefix = "lisette-" + triple,
    )
    ctx.file("BUILD.bazel", 'exports_files(["lis"])\n')

lis_release = repository_rule(
    implementation = _lis_release_impl,
    doc = "The released `lis` binary of one version for one platform.",
    attrs = {
        "version": attr.string(mandatory = True),
        "platform": attr.string(mandatory = True),
    },
)

def _lis_prelude_impl(ctx):
    version = ctx.attr.version
    pins = LIS_VERSIONS[version]
    base = "https://proxy.golang.org/{}/@v/v{}".format(PRELUDE_MODULE, version)

    # proxy/ is a GOPROXY directory: `go mod tidy` inside `lis emit` resolves
    # the prelude from it with no network.
    at_v = "proxy/{}/@v/".format(PRELUDE_MODULE)
    ctx.download(url = base + ".zip", output = at_v + "v{}.zip".format(version), sha256 = pins.prelude_zip_sha256)
    ctx.download(url = base + ".mod", output = at_v + "v{}.mod".format(version), sha256 = pins.prelude_mod_sha256)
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
    attrs = {"version": attr.string(mandatory = True)},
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

def _lis_toolchains_impl(ctx):
    version = ctx.attr.version
    build = ['load("@rules_lisette//lisette:toolchain.bzl", "lis_toolchain")\n']
    for platform in sorted(LIS_VERSIONS[version].platforms):
        build.append("""
lis_toolchain(
    name = "lis_{platform}",
    version = "{version}",
    lis = "@lis_{platform}//:lis",
    lis_typedef = "@lis_typedef_host//:lis_typedef",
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
""".format(platform = platform, version = version, constraints = repr(PLATFORM_CONSTRAINTS[platform])))
    ctx.file("BUILD.bazel", "".join(build))

lis_toolchains = repository_rule(
    implementation = _lis_toolchains_impl,
    doc = "One toolchain per platform lis is released for. Only the one that matches is fetched.",
    attrs = {"version": attr.string(mandatory = True)},
)
