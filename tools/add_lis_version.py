#!/usr/bin/env python3
"""Adds a lis release to lisette/private/versions.bzl.

    tools/add_lis_version.py 0.13.3             # print the entry
    tools/add_lis_version.py 0.13.3 --write     # put it in the table
    tools/add_lis_version.py 0.13.3 --write --default   # and make it the default
    tools/add_lis_version.py --latest --write   # the newest release on GitHub

The checksum of each compiler archive is the `.sha256` file published beside
it in the GitHub release; the prelude's .zip and .mod and the typedef
generator's .zip are downloaded from proxy.golang.org and hashed here. Nothing is built or run: whether the rules
work with the new version is for tests/rules/run.sh to say, with
`lisette.toolchain(version = ...)` or after moving the default.

Needs python3 and network; no other dependency.
"""

import argparse
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request

REPO = "ivov/lisette"
PRELUDE = "github.com/ivov/lisette/prelude"
BINDGEN = "github.com/ivov/lisette/bindgen"
GOPROXY = "https://proxy.golang.org"
# The same platforms and triples as RELEASE_TRIPLES in versions.bzl.
TRIPLES = {
    "darwin_arm64": "aarch64-apple-darwin",
    "darwin_amd64": "x86_64-apple-darwin",
    "linux_arm64": "aarch64-unknown-linux-musl",
    "linux_amd64": "x86_64-unknown-linux-musl",
}
VERSIONS_BZL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lisette", "private", "versions.bzl")
ENTRY = re.compile(r'    "(\d+\.\d+\.\d+)": struct\(\n.*?\n    \),\n', re.S)
SHA256 = re.compile(r"^[0-9a-f]{64}$")


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "rules_lisette-add-version"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        sys.exit("{}: HTTP {}".format(url, error.code))
    except urllib.error.URLError as error:
        sys.exit("{}: {}".format(url, error.reason))


def latest_version():
    release = json.loads(fetch("https://api.github.com/repos/{}/releases/latest".format(REPO)))
    tag = release["tag_name"]
    if not tag.startswith("lisette-v"):
        sys.exit("the latest release is tagged {}, not lisette-v<version>".format(tag))
    return tag[len("lisette-v"):]


def entry_for(version):
    lines = ['    "{}": struct('.format(version), "        archives = {"]
    for platform, triple in TRIPLES.items():
        url = "https://github.com/{}/releases/download/lisette-v{}/lisette-{}.tar.xz.sha256".format(REPO, version, triple)
        words = fetch(url).decode().split()
        if not words or not SHA256.match(words[0]):
            sys.exit("{} does not start with a SHA-256".format(url))
        lines.append('            "{}": "{}",'.format(platform, words[0]))
    lines.append("        },")
    for kind in ("zip", "mod"):
        url = "{}/{}/@v/v{}.{}".format(GOPROXY, PRELUDE, version, kind)
        lines.append('        prelude_{}_sha256 = "{}",'.format(kind, hashlib.sha256(fetch(url)).hexdigest()))
    url = "{}/{}/@v/v{}.zip".format(GOPROXY, BINDGEN, version)
    lines.append('        bindgen_zip_sha256 = "{}",'.format(hashlib.sha256(fetch(url)).hexdigest()))
    lines.append("    ),")
    return "\n".join(lines) + "\n"


def key(version):
    return tuple(int(part) for part in version.split("."))


def write(version, entry, make_default):
    with open(VERSIONS_BZL) as f:
        text = f.read()
    start = text.index("LIS_VERSIONS = {\n") + len("LIS_VERSIONS = {\n")
    end = text.index("\n}\n", start) + 1
    table = text[start:end]
    entries = {match.group(1): match.group(0) for match in ENTRY.finditer(table)}
    if "".join(entries.values()) != table:
        sys.exit("{}: LIS_VERSIONS is not in the form this script writes; add the entry by hand".format(VERSIONS_BZL))
    if entries.get(version) == entry and not make_default:
        print("{} is already in the table, with these checksums.".format(version))
        return
    if version in entries and entries[version] != entry:
        sys.exit("{} is in the table with other checksums. A release does not change: look into it before replacing the entry.".format(version))
    entries[version] = entry
    text = text[:start] + "".join(entries[v] for v in sorted(entries, key=key)) + text[end:]
    if make_default:
        text, count = re.subn(r'^DEFAULT_LIS_VERSION = "[^"]*"$', 'DEFAULT_LIS_VERSION = "{}"'.format(version), text, flags=re.M)
        if count != 1:
            sys.exit("{}: no DEFAULT_LIS_VERSION line".format(VERSIONS_BZL))
    with open(VERSIONS_BZL, "w") as f:
        f.write(text)
    print("Wrote {} to {}{}.".format(version, os.path.relpath(VERSIONS_BZL), ", now the default" if make_default else ""))
    if make_default:
        print("lis_typedef is built on the parser crates of one version: see tools/lis_typedef/Cargo.toml.")
    print("Try it: tests/rules/run.sh" if make_default else 'Try it: lisette.toolchain(version = "{}") in a MODULE.bazel.'.format(version))


def main():
    parser = argparse.ArgumentParser(description="Adds a lis release to lisette/private/versions.bzl.")
    parser.add_argument("version", nargs="?", help="such as 0.13.3")
    parser.add_argument("--latest", action="store_true", help="the newest release on GitHub")
    parser.add_argument("--write", action="store_true", help="edit versions.bzl; without it the entry is printed")
    parser.add_argument("--default", action="store_true", help="with --write: make it the default version")
    args = parser.parse_args()
    if bool(args.version) == args.latest:
        parser.error("give a version, or --latest")
    if args.default and not args.write:
        parser.error("--default needs --write")
    version = latest_version() if args.latest else args.version.removeprefix("v")
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        parser.error("{} is not a version like 0.13.3".format(version))
    entry = entry_for(version)
    if args.write:
        write(version, entry, args.default)
    else:
        sys.stdout.write(entry)


if __name__ == "__main__":
    main()
