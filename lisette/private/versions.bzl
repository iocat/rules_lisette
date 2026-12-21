"""The lis releases the rules know, with the checksums of everything fetched.

The compiler archives are the assets of github.com/ivov/lisette release
`lisette-v<version>`; the prelude is the Go module
github.com/ivov/lisette/prelude as served by proxy.golang.org.
"""

LIS_VERSIONS = {
    "0.13.2": struct(
        # platform -> (release triple, sha256 of lisette-<triple>.tar.xz)
        platforms = {
            "darwin_arm64": ("aarch64-apple-darwin", "e212f41a088716e64458960c82fbf896f9afa3d8afd550ad99ce717fd5863c3f"),
            "darwin_amd64": ("x86_64-apple-darwin", "afa7b1f612caa4c70219490795459d71c578d85fb109b3cf23dad9f477fc90ee"),
            "linux_arm64": ("aarch64-unknown-linux-musl", "33e7c4a1e97f697e0b35ecfae49cce8c3f23ebe51324b438ab97ea3fe773b76e"),
            "linux_amd64": ("x86_64-unknown-linux-musl", "b0dab56576addde7f0d1839b72155ea3b11a911d6ec6e6c869d20b8e7c843e05"),
        },
        prelude_zip_sha256 = "ce2f39cfeef9b699303d68e20dbcba3b06f071dccc737129f2b597ae9f147336",
        prelude_mod_sha256 = "3e282be41f0bd29e5f94353ef21604695b40b799819bad90a9492d962f78f0a8",
    ),
}

# The lis_typedef in //tools/lis_typedef is built on the parser crates of this
# version (see its Cargo.toml).
DEFAULT_LIS_VERSION = "0.13.2"

PLATFORM_CONSTRAINTS = {
    "darwin_arm64": ["@platforms//os:macos", "@platforms//cpu:arm64"],
    "darwin_amd64": ["@platforms//os:macos", "@platforms//cpu:x86_64"],
    "linux_arm64": ["@platforms//os:linux", "@platforms//cpu:arm64"],
    "linux_amd64": ["@platforms//os:linux", "@platforms//cpu:x86_64"],
}
