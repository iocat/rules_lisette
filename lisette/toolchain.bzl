"""The Lisette toolchain: one pinned `lis` for the whole build."""

load("@rules_go//go:def.bzl", "GoArchive")
load("//lisette/private:providers.bzl", "LisToolchainInfo")

def _lis_toolchain_impl(ctx):
    if ctx.attr.note:
        # Once per analysis of a build that uses the toolchain.
        # buildifier: disable=print
        print("\nWARNING: " + ctx.attr.note)
    return [platform_common.ToolchainInfo(
        lis = LisToolchainInfo(
            version = ctx.attr.version,
            lis = ctx.file.lis,
            lis_typedef = ctx.file.lis_typedef,
            lis_bindgen = ctx.file.lis_bindgen,
            goproxy = ctx.attr.goproxy[DefaultInfo].files,
            goproxy_root = ctx.file.goproxy_root,
            prelude = ctx.attr.prelude[GoArchive],
        ),
    )]

lis_toolchain = rule(
    implementation = _lis_toolchain_impl,
    doc = "Describes one Lisette compiler. Everything here must be of the same lis version: " +
          "upstream and downstream targets have to agree on how types are laid out in Go.",
    attrs = {
        "version": attr.string(mandatory = True, doc = "The lis version, e.g. 0.13.2. It is part of the path a typedef is staged at."),
        "note": attr.string(doc = "Printed as a warning when the toolchain is used, for a compiler that is not of the version lis_typedef's parser is."),
        "lis": attr.label(mandatory = True, allow_single_file = True, cfg = "exec", doc = "The lis binary."),
        "lis_typedef": attr.label(mandatory = True, allow_single_file = True, cfg = "exec", doc = "The typedef extractor."),
        "lis_bindgen": attr.label(allow_single_file = True, cfg = "exec", doc = "Lisette's typedef generator for Go packages, the bindgen module of the same version. Without it no go_library can be a dependency of a Lisette target."),
        "goproxy": attr.label(mandatory = True, doc = "The files of a GOPROXY directory holding the prelude module, for `go mod tidy` inside `lis emit`."),
        "goproxy_root": attr.label(mandatory = True, allow_single_file = True, doc = "A file at the top of that directory."),
        "prelude": attr.label(mandatory = True, providers = [GoArchive], doc = "The go_library of the prelude module."),
    },
)
