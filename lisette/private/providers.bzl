"""Providers of the Lisette rules."""

LisInfo = provider(
    doc = "What a Lisette library gives the targets that depend on it.",
    fields = {
        "importpath": "The Go module path of the library; consumers write `import \"go:<importpath>\"`.",
        "relaxed": "True if the library has no typedef and is compiled from source with each consumer.",
        "typedef": "The library's `.d.lis` typedef (File), or None for a relaxed library.",
        "transitive_typedefs": "Depset of typedef_entry: every typedef a consumer's emit must stage.",
        "relaxed_packages": "Depset, dependencies first, of struct(package, srcs): the relaxed libraries a consumer compiles as sub-packages of its own project.",
        "go_archives": "Depset of GoArchive: the Go a consumer of a relaxed library must compile against. Empty for a strict library, whose target provides GoArchive itself.",
        "go_typedefs": "Depset of directories (File), one per go_library among the dependencies, each with the typedefs of that package and of the packages its API names. A consumer's emit stages them all.",
    },
)

LisToolchainInfo = provider(
    doc = "One pinned Lisette compiler and what must match its version.",
    fields = {
        "version": "The lis version, e.g. 0.13.2.",
        "lis": "The lis binary (File).",
        "lis_typedef": "The typedef extractor (File), built on the parser of the same version.",
        "lis_bindgen": "Lisette's typedef generator for Go packages (File), of the same version, or None: then no go_library can be a dependency.",
        "goproxy": "Depset of the files of a GOPROXY directory holding the prelude module.",
        "goproxy_root": "A file at the top of that directory (File).",
        "prelude": "GoArchive of github.com/ivov/lisette/prelude at the compiler's version.",
    },
)

LisGoTypedefInfo = provider(
    doc = "The Lisette typedefs of a go_library, made by the aspect on the deps of the Lisette rules.",
    fields = {
        "importpath": "The package's import path.",
        "typedefs": "A directory (File): <package path>/<name>.d.lis for the package and for each package its API names, and manifest.txt.",
    },
)

def typedef_entry(importpath, typedef, module = None, version = ""):
    """One typedef for an emit to stage.

    Args:
      importpath: the Go package the typedef describes.
      typedef: the .d.lis File.
      module: the Go module that holds the package; a Lisette library is a
        module of its own.
      version: the module's version; empty for a Lisette library, which is
        declared at a placeholder version.
    """
    return struct(importpath = importpath, typedef = typedef, module = module or importpath, version = version)
