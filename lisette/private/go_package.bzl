"""lis_go_package: one package of a third-party Go module, for lis deps."""

load("@rules_go//go:def.bzl", "GoArchive", "GoInfo")
load(":providers.bzl", "LisInfo", "typedef_entry")

def _lis_go_package_impl(ctx):
    # A typedef may name types of the module's other packages, so a consumer
    # stages every typedef the module has.
    entries = [
        typedef_entry(package, target[DefaultInfo].files.to_list()[0], module = ctx.attr.module, version = ctx.attr.version)
        for target, package in ctx.attr.module_typedefs.items()
    ]
    return [
        DefaultInfo(files = depset([ctx.file.typedef])),
        LisInfo(
            importpath = ctx.attr.importpath,
            relaxed = False,
            typedef = ctx.file.typedef,
            transitive_typedefs = depset(entries),
            relaxed_packages = depset(order = "postorder"),
            go_archives = depset(),
            go_typedefs = depset(),
        ),
        ctx.attr.go[GoInfo],
        ctx.attr.go[GoArchive],
    ]

lis_go_package = rule(
    implementation = _lis_go_package_impl,
    doc = "A Go package with a Lisette typedef: what a lis_library needs to import third-party Go. " +
          "Written by lisette.go_module; Lisette code imports it as `import \"go:<importpath>\"`.",
    attrs = {
        "go": attr.label(mandatory = True, providers = [GoInfo, GoArchive], doc = "The go_library of the package."),
        "importpath": attr.string(mandatory = True),
        "module": attr.string(mandatory = True, doc = "The module that holds the package."),
        "version": attr.string(mandatory = True, doc = "The module's version."),
        "typedef": attr.label(mandatory = True, allow_single_file = [".lis"]),
        "module_typedefs": attr.label_keyed_string_dict(
            allow_files = [".lis"],
            doc = "Every typedef of the module, by file, with the package it describes.",
        ),
    },
    provides = [LisInfo, GoInfo, GoArchive],
)
