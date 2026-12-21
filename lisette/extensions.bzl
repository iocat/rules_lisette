"""The module extension that fetches the Lisette toolchain."""

load("//lisette/private:repositories.bzl", "lis_prelude", "lis_release", "lis_toolchains", "lis_typedef_host")
load("//lisette/private:versions.bzl", "DEFAULT_LIS_VERSION", "LIS_VERSIONS")

def _lisette_impl(ctx):
    version = DEFAULT_LIS_VERSION
    for platform in LIS_VERSIONS[version].platforms:
        lis_release(name = "lis_" + platform, version = version, platform = platform)
    lis_prelude(name = "lis_prelude", version = version)
    lis_typedef_host(
        name = "lis_typedef_host",
        manifest = Label("//tools/lis_typedef:Cargo.toml"),
        srcs = [
            Label("//tools/lis_typedef:Cargo.toml"),
            Label("//tools/lis_typedef:Cargo.lock"),
            Label("//tools/lis_typedef:src/main.rs"),
            Label("//tools/lis_typedef:src/extract.rs"),
        ],
    )
    lis_toolchains(name = "lis_toolchains", version = version)

lisette = module_extension(
    implementation = _lisette_impl,
    doc = "Fetches lis {}, its prelude module and lis_typedef, and declares their toolchains.".format(DEFAULT_LIS_VERSION),
)
