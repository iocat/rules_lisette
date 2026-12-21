"""The module extension that fetches the Lisette toolchain."""

load("@go_host_compatible_sdk_label//:defs.bzl", "HOST_COMPATIBLE_SDK")
load("//lisette/private:go_module.bzl", "lis_go_module")
load("//lisette/private:repositories.bzl", "lis_bindgen_host", "lis_prelude", "lis_release", "lis_toolchains", "lis_typedef_host")
load("//lisette/private:versions.bzl", "DEFAULT_GOPROXY", "DEFAULT_LIS_VERSION", "DEFAULT_RELEASE_URL", "LIS_TYPEDEF_PARSER_VERSION", "LIS_VERSIONS", "PLATFORM_CONSTRAINTS", "RELEASE_TRIPLES", "TESTED_WITH_PARSER")

def _pick_release(ctx):
    """The one release this build uses: what the root module picked, or the default.

    Returns a struct of version, archives (platform -> sha256), binaries
    (platform -> label), url, goproxy and the prelude checksums.
    """
    releases = {
        version: struct(
            version = version,
            archives = pins.archives,
            binaries = {},
            url = DEFAULT_RELEASE_URL,
            goproxy = DEFAULT_GOPROXY,
            prelude_zip_sha256 = pins.prelude_zip_sha256,
            prelude_mod_sha256 = pins.prelude_mod_sha256,
            bindgen_zip_sha256 = pins.bindgen_zip_sha256,
        )
        for version, pins in LIS_VERSIONS.items()
    }
    picked = None
    for mod in ctx.modules:
        if not mod.is_root:
            # One compiler for the whole build, and the root module owns that
            # choice: a dependency's pick or release is not looked at.
            continue
        for tag in mod.tags.release:
            binaries = {platform: str(label) for label, platform in tag.binaries.items()}
            for platform in list(tag.archives) + list(binaries):
                if platform not in PLATFORM_CONSTRAINTS:
                    fail("lisette.release {}: no platform {}; there are {}".format(tag.version, platform, ", ".join(sorted(PLATFORM_CONSTRAINTS))))
            for platform in tag.archives:
                if platform in binaries:
                    fail("lisette.release {}: {} has both an archive and a binary".format(tag.version, platform))
                if len(tag.archives[platform]) != 64:
                    fail("lisette.release {}: the archive of {} needs a SHA-256 of 64 hex digits".format(tag.version, platform))
            if not tag.archives and not binaries:
                fail("lisette.release {}: give archives, binaries, or both".format(tag.version))

            # A release the root module declares replaces a built-in one of
            # the same version: that is how a mirror or a patched build of a
            # known version is used.
            releases[tag.version] = struct(
                version = tag.version,
                archives = tag.archives,
                binaries = binaries,
                url = tag.url or DEFAULT_RELEASE_URL,
                goproxy = tag.goproxy or DEFAULT_GOPROXY,
                prelude_zip_sha256 = tag.prelude_zip_sha256,
                prelude_mod_sha256 = tag.prelude_mod_sha256,
                bindgen_zip_sha256 = tag.bindgen_zip_sha256,
            )
        for tag in mod.tags.toolchain:
            if picked and picked != tag.version:
                fail("lisette.toolchain: asked for {} and for {}; a build has one lis".format(picked, tag.version))
            picked = tag.version
    version = picked or DEFAULT_LIS_VERSION
    if version not in releases:
        fail("lisette.toolchain: the rules have no checksums for lis {}. They know {}. Declare it with lisette.release(version = \"{}\", ...).".format(
            version,
            ", ".join(sorted(releases)),
            version,
        ))
    return releases[version]

def _parser_note(release):
    """What a build is told when its compiler and lis_typedef's parser differ."""
    version = release.version
    parser = LIS_TYPEDEF_PARSER_VERSION
    if version == parser:
        return ""
    declared = version not in LIS_VERSIONS or release.binaries or LIS_VERSIONS[version].archives != release.archives
    if version in TESTED_WITH_PARSER and not declared:
        return ("lis {v} is the compiler, and lis_typedef reads sources with the {p} parser. The two passed the rules' " +
                "test together; a file with syntax that {p} does not have is refused by lis_typedef.").format(v = version, p = parser)
    return ("lis {v} is the compiler, and lis_typedef reads sources with the {p} parser. This pair is untested{why}: " +
            "lis_typedef may refuse syntax the compiler takes, and the staging in lis_emit follows {p}. " +
            "tests/rules/run.sh says whether they work together.").format(
        v = version,
        p = parser,
        why = " (the release is declared by this repository)" if declared else "",
    )

def _lisette_impl(ctx):
    release = _pick_release(ctx)
    version = release.version

    # platform -> the label of its lis binary
    lis = dict(release.binaries)
    for platform, sha256 in release.archives.items():
        triple = RELEASE_TRIPLES[platform]
        lis_release(
            name = "lis_" + platform,
            url = release.url.format(version = version, triple = triple, platform = platform),
            sha256 = sha256,
            strip_prefix = "lisette-" + triple,
        )
        lis[platform] = "@lis_{}//:lis".format(platform)
    lis_prelude(
        name = "lis_prelude",
        version = version,
        zip_sha256 = release.prelude_zip_sha256,
        mod_sha256 = release.prelude_mod_sha256,
        goproxy = release.goproxy,
    )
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

    # The generator of typedefs for Go packages, for go_library dependencies.
    # A release declared without its checksum has none.
    if release.bindgen_zip_sha256:
        lis_bindgen_host(
            name = "lis_bindgen_host",
            version = version,
            zip_sha256 = release.bindgen_zip_sha256,
            goproxy = release.goproxy,
            go_sdk = HOST_COMPATIBLE_SDK,
        )
    lis_toolchains(
        name = "lis_toolchains",
        version = version,
        note = _parser_note(release),
        lis = lis,
        lis_bindgen = "@lis_bindgen_host//:lis_bindgen" if release.bindgen_zip_sha256 else "",
    )

    # Third-party Go modules, with typedefs generated at fetch time.
    seen = {}
    for mod in ctx.modules:
        for tag in mod.tags.go_module:
            if tag.path in seen:
                if seen[tag.path] != tag.version:
                    fail("lisette.go_module: {} is asked for at {} and at {}".format(tag.path, seen[tag.path], tag.version))
                continue
            seen[tag.path] = tag.version
            host = _host_platform(ctx)
            if host not in lis:
                fail("lisette.go_module: lis {} has no compiler for this host ({}), and typedefs are generated on the host".format(version, host))
            lis_go_module(
                name = tag.name or go_module_repo_name(tag.path),
                module = tag.path,
                version = tag.version,
                zip_sha256 = tag.zip_sha256,
                mod_sha256 = tag.mod_sha256,
                packages = tag.packages,
                lis = lis[host],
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
    return "{}_{}".format(goos, goarch)

_toolchain = tag_class(
    doc = ("Picks the lis version of the build. Only the root module's pick counts. Without one the build uses " +
           "lis {}. The version is one the rules have checksums for ({}), or one the root module declares with " +
           "lisette.release.").format(DEFAULT_LIS_VERSION, ", ".join(sorted(LIS_VERSIONS))),
    attrs = {
        "version": attr.string(mandatory = True, doc = "The lis version, such as 0.13.2."),
    },
)

_release = tag_class(
    doc = "Declares a lis release the rules have no checksums for, or replaces one they have: a newer or older " +
          "version, a mirror, or a build of your own. Only the root module's releases count. Pick it with " +
          "lisette.toolchain(version = ...).",
    attrs = {
        "version": attr.string(mandatory = True, doc = "What `lis version` of this compiler reports, such as 0.13.1. It is part of the path typedefs are staged at, and the version of the prelude module."),
        "archives": attr.string_dict(doc = "platform -> SHA-256 of that platform's release archive. Platforms: " + ", ".join(sorted(PLATFORM_CONSTRAINTS)) + "."),
        "url": attr.string(doc = "Where an archive is, with {version}, {triple} (such as aarch64-apple-darwin) and {platform} (such as darwin_arm64) filled in. It unpacks to lisette-{triple}/lis. Default: the GitHub release."),
        "binaries": attr.label_keyed_string_dict(allow_files = True, doc = "lis binary -> platform, for compilers that are files in the repository or built by it, in place of an archive."),
        "prelude_zip_sha256": attr.string(mandatory = True, doc = "SHA-256 of <goproxy>/github.com/ivov/lisette/prelude/@v/v<version>.zip."),
        "prelude_mod_sha256": attr.string(mandatory = True, doc = "SHA-256 of the .mod beside it."),
        "bindgen_zip_sha256": attr.string(doc = "SHA-256 of <goproxy>/github.com/ivov/lisette/bindgen/@v/v<version>.zip, Lisette's typedef generator for Go packages. Without it no go_library can be a dependency of a Lisette target."),
        "goproxy": attr.string(doc = "The Go module proxy the prelude and the generator are fetched from. Default: https://proxy.golang.org."),
    },
)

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
    doc = "Fetches one lis release, its prelude module and lis_typedef, and declares their toolchains.",
    tag_classes = {"go_module": _go_module, "toolchain": _toolchain, "release": _release},
)
