"""The lis releases the rules know, with the checksums of everything fetched.

The compiler archives are the assets of github.com/ivov/lisette release
`lisette-v<version>`; the prelude is the Go module
github.com/ivov/lisette/prelude as served by proxy.golang.org.

A repository picks one of these with `lisette.toolchain(version = ...)`, or
declares a release of its own with `lisette.release(...)`: see
//lisette:extensions.bzl. To add a release here, copy the `.sha256` assets of
the GitHub release and the checksums of the prelude's .zip and .mod.
"""

# platform -> the triple in the name of a release archive, lisette-<triple>.tar.xz
RELEASE_TRIPLES = {
    "darwin_arm64": "aarch64-apple-darwin",
    "darwin_amd64": "x86_64-apple-darwin",
    "linux_arm64": "aarch64-unknown-linux-musl",
    "linux_amd64": "x86_64-unknown-linux-musl",
}

DEFAULT_RELEASE_URL = "https://github.com/ivov/lisette/releases/download/lisette-v{version}/lisette-{triple}.tar.xz"
DEFAULT_GOPROXY = "https://proxy.golang.org"

# archives: platform -> SHA-256 of lisette-<triple>.tar.xz. prelude and
# bindgen: the Go modules github.com/ivov/lisette/{prelude,bindgen} at the
# same version. Written by tools/add_lis_version.py.
LIS_VERSIONS = {
    "0.13.0": struct(
        archives = {
            "darwin_arm64": "024d6e8649292fa4629603b11294b0d2b0771c989e28be29a91fb3b9ba74681c",
            "darwin_amd64": "b5a9b142beade42acf370b8b5f053f3648aade995ee1d3d39c9615bfc13581ec",
            "linux_arm64": "c93b2527a51f748d10c92692d149a40cc9c5ecbf7dfb6fa792a73387fb55c198",
            "linux_amd64": "5668757aa7adb38a30a4166aa6a93470bafd9283a8a8b4b6de9942a00c6e1a26",
        },
        prelude_zip_sha256 = "757a56164a56d24ca3063d8726e8d654f7c1a9677373db12b3dd1cb493d1b737",
        prelude_mod_sha256 = "3e282be41f0bd29e5f94353ef21604695b40b799819bad90a9492d962f78f0a8",
        bindgen_zip_sha256 = "0f3f0669f65e2040d4c4d531aa14b94f1a4a333438581a53f7aa04f922cb1841",
    ),
    "0.13.1": struct(
        archives = {
            "darwin_arm64": "1cd325bde5aa6e446979ea8cfcb8a15ef4be892ae56d7a63c36c6c7cb2aeaf2d",
            "darwin_amd64": "428c7bcdce8cb58ebfffa6aafa663a4a015c8f90edbdef92b2b0e7ecbda3127e",
            "linux_arm64": "ae291e3ea6fc54d55b44a492f01377a9ac4c3043d630ca9cf0b891658bb4c111",
            "linux_amd64": "2cbc0a412293130e8b05d5ae9ec492dcba898859f3b02746592f43f7efb9d68e",
        },
        prelude_zip_sha256 = "d3ed7cd3dabea0f26314a6b59a41fb233f9b15f3b22200e2aa78042473941ae0",
        prelude_mod_sha256 = "3e282be41f0bd29e5f94353ef21604695b40b799819bad90a9492d962f78f0a8",
        bindgen_zip_sha256 = "acd444dc6e29c709fe76c94bd6ffb4a6cfcd94cdfecefe0daafb8cb336297bc4",
    ),
    "0.13.2": struct(
        archives = {
            "darwin_arm64": "e212f41a088716e64458960c82fbf896f9afa3d8afd550ad99ce717fd5863c3f",
            "darwin_amd64": "afa7b1f612caa4c70219490795459d71c578d85fb109b3cf23dad9f477fc90ee",
            "linux_arm64": "33e7c4a1e97f697e0b35ecfae49cce8c3f23ebe51324b438ab97ea3fe773b76e",
            "linux_amd64": "b0dab56576addde7f0d1839b72155ea3b11a911d6ec6e6c869d20b8e7c843e05",
        },
        prelude_zip_sha256 = "ce2f39cfeef9b699303d68e20dbcba3b06f071dccc737129f2b597ae9f147336",
        prelude_mod_sha256 = "3e282be41f0bd29e5f94353ef21604695b40b799819bad90a9492d962f78f0a8",
        bindgen_zip_sha256 = "187ae7b2db1889c8107381ca615b847e801d9bc58969804b4c8b916def2d3c42",
    ),
}

# The version a build gets when its root module does not pick one.
DEFAULT_LIS_VERSION = "0.13.2"

# The version of the compiler's parser crates that //tools/lis_typedef is
# built on (its Cargo.toml), whichever compiler a build picks. The two move
# together: tools/add_lis_version.py --default changes this, the Cargo files
# and DEFAULT_LIS_VERSION in one step, and --check says if they differ.
LIS_TYPEDEF_PARSER_VERSION = "0.13.2"

# The compiler versions that passed tests/rules/run.sh with that parser. A
# build with another compiler is told so: syntax its compiler takes may be
# refused by lis_typedef. Written by tools/add_lis_version.py --tested.
TESTED_WITH_PARSER = ["0.13.0", "0.13.1", "0.13.2"]

PLATFORM_CONSTRAINTS = {
    "darwin_arm64": ["@platforms//os:macos", "@platforms//cpu:arm64"],
    "darwin_amd64": ["@platforms//os:macos", "@platforms//cpu:x86_64"],
    "linux_arm64": ["@platforms//os:linux", "@platforms//cpu:arm64"],
    "linux_amd64": ["@platforms//os:linux", "@platforms//cpu:x86_64"],
}
