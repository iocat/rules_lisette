"""The module extension that fetches the Lisette toolchain."""

load("@go_host_compatible_sdk_label//:defs.bzl", "HOST_COMPATIBLE_SDK")
load("//lisette/private:go_module.bzl", "lis_go_module")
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

    # Third-party Go modules, with typedefs generated at fetch time.
    host = _host_platform(ctx)
    seen = {}
    for mod in ctx.modules:
        for tag in mod.tags.go_module:
            if tag.path in seen:
                if seen[tag.path] != tag.version:
                    fail("lisette.go_module: {} is asked for at {} and at {}".format(tag.path, seen[tag.path], tag.version))
                continue
            seen[tag.path] = tag.version
            lis_go_module(
                name = tag.name or go_module_repo_name(tag.path),
                module = tag.path,
                version = tag.version,
                zip_sha256 = tag.zip_sha256,
                mod_sha256 = tag.mod_sha256,
                packages = tag.packages,
                lis = "@lis_{}//:lis".format(host),
                lis_version = version,
                platform = host,
                go_sdk = HOST_COMPATIBLE_SDK,
            )

def go_module_repo_name(path):
    """The repository of a lisette.go_module: github.com/google/uuid -> lis_go_github_com_google_uuid."""
    return "lis_go_" + "".join([c if c.isalnum() else "_" for c in path.elems()])

def _host_platform(ctx):
    name = ctx.os.name.lower()
    goos = "darwin" if name.startswith("mac") else "linux" if name.startswith("linux") else None
    goarch = {"aarch64": "arm64", "arm64": "arm64", "amd64": "amd64", "x86_64": "amd64"}.get(ctx.os.arch)
    platform = "{}_{}".format(goos, goarch)
    if platform not in LIS_VERSIONS[DEFAULT_LIS_VERSION].platforms:
        fail("lis {} has no release for this host ({} {})".format(DEFAULT_LIS_VERSION, ctx.os.name, ctx.os.arch))
    return platform

_go_module = tag_class(
    doc = "A third-party Go module for Lisette code to import. Its typedefs are generated when it is fetched, " +
          "by the stock generator; the build then needs no network. Only modules that import nothing but the " +
          "standard library are handled.",
    attrs = {
        "path": attr.string(mandatory = True, doc = "The module path, such as github.com/google/uuid."),
        "version": attr.string(mandatory = True, doc = "The version, such as v1.6.0."),
        "zip_sha256": attr.string(mandatory = True, doc = "SHA-256 of https://proxy.golang.org/<path>/@v/<version>.zip."),
        "mod_sha256": attr.string(mandatory = True, doc = "SHA-256 of https://proxy.golang.org/<path>/@v/<version>.mod."),
        "packages": attr.string_list(doc = "The packages to make typedefs for. Default: the module's root package."),
        "name": attr.string(doc = "The repository name. Default: lis_go_ and the module path with _ for every other character."),
    },
)

lisette = module_extension(
    implementation = _lisette_impl,
    doc = "Fetches lis {}, its prelude module and lis_typedef, and declares their toolchains.".format(DEFAULT_LIS_VERSION),
    tag_classes = {"go_module": _go_module},
)
