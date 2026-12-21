#!/usr/bin/env python3
"""Adds a lis release to lisette/private/versions.bzl.

    tools/add_lis_version.py 0.13.3             # print the entry
    tools/add_lis_version.py 0.13.3 --write     # put it in the table
    tools/add_lis_version.py 0.13.3 --write --default   # and make it the default
    tools/add_lis_version.py --latest --write   # the newest release on GitHub
    tools/add_lis_version.py 0.13.3 --tested    # it passed tests/rules/run.sh
    tools/add_lis_version.py --check            # do the versions agree?

The default compiler and the parser lis_typedef is built on move together.
--default changes both: DEFAULT_LIS_VERSION and LIS_TYPEDEF_PARSER_VERSION in
versions.bzl, the two crates in tools/lis_typedef/Cargo.toml, and Cargo.lock
(with cargo, which must be on PATH). It empties TESTED_WITH_PARSER, the list
of compilers known to work with that parser; --tested puts a version back
after the tests passed. A build whose compiler is not on the list is warned.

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
import subprocess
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
CARGO_TOML = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lis_typedef", "Cargo.toml")
CRATES = ("lisette-syntax", "lisette-format")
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


def setting(text, name):
    match = re.search(r'^{} = (.*)$'.format(name), text, flags=re.M)
    if not match:
        sys.exit("{}: no {} line".format(VERSIONS_BZL, name))
    return json.loads(match.group(1))


def set_setting(text, name, value):
    return re.sub(r'^{} = .*$'.format(name), lambda _: "{} = {}".format(name, json.dumps(value)), text, count=1, flags=re.M)


def cargo_pins():
    with open(CARGO_TOML) as f:
        text = f.read()
    return {crate: (re.search(r'^{} = "=([^"]*)"$'.format(crate), text, flags=re.M) or [None, None])[1] for crate in CRATES}


def check():
    """The default compiler, the parser version and the Cargo pins are one number."""
    with open(VERSIONS_BZL) as f:
        text = f.read()
    default = setting(text, "DEFAULT_LIS_VERSION")
    parser = setting(text, "LIS_TYPEDEF_PARSER_VERSION")
    tested = setting(text, "TESTED_WITH_PARSER")
    problems = []
    if default != parser:
        problems.append("DEFAULT_LIS_VERSION is {} and LIS_TYPEDEF_PARSER_VERSION is {}".format(default, parser))
    for crate, pin in cargo_pins().items():
        if pin != parser:
            problems.append("tools/lis_typedef/Cargo.toml pins {} at {}, and LIS_TYPEDEF_PARSER_VERSION is {}".format(crate, pin, parser))
    if problems:
        sys.exit("The compiler and the parser of lis_typedef are out of step:\n  " + "\n  ".join(problems) +
                 "\nMove them together: tools/add_lis_version.py <version> --write --default")
    print("Default compiler, parser and Cargo pins: {}.".format(default))
    if default not in tested:
        print("{} is not in TESTED_WITH_PARSER yet: run tests/rules/run.sh, then tools/add_lis_version.py {} --tested".format(default, default))


def mark_tested(version):
    with open(VERSIONS_BZL) as f:
        text = f.read()
    tested = setting(text, "TESTED_WITH_PARSER")
    if version in tested:
        print("{} is already in TESTED_WITH_PARSER.".format(version))
        return
    with open(VERSIONS_BZL, "w") as f:
        f.write(set_setting(text, "TESTED_WITH_PARSER", sorted(tested + [version], key=key)))
    print("Recorded: lis {} passed with the {} parser.".format(version, setting(text, "LIS_TYPEDEF_PARSER_VERSION")))


def move_parser(version):
    """Pins lis_typedef's crates at the version and refreshes Cargo.lock."""
    with open(CARGO_TOML) as f:
        text = f.read()
    for crate in CRATES:
        text, count = re.subn(r'^{} = "=[^"]*"$'.format(crate), '{} = "={}"'.format(crate, version), text, flags=re.M)
        if count != 1:
            sys.exit("{}: no pinned {} line".format(CARGO_TOML, crate))
    with open(CARGO_TOML, "w") as f:
        f.write(text)
    command = ["cargo", "update", "--manifest-path", CARGO_TOML] + list(CRATES)
    try:
        result = subprocess.run(command)
    except FileNotFoundError:
        sys.exit("cargo is not on PATH: Cargo.toml is changed and Cargo.lock is not. Run: " + " ".join(command))
    if result.returncode != 0:
        sys.exit("`{}` failed: Cargo.toml is changed and Cargo.lock is not.".format(" ".join(command)))


def write(version, entry, make_default):
    with open(VERSIONS_BZL) as f:
        text = f.read()
    start = text.index("LIS_VERSIONS = {\n") + len("LIS_VERSIONS = {\n")
    end = text.index("\n}\n", start) + 1
    table = text[start:end]
    entries = {match.group(1): match.group(0) for match in ENTRY.finditer(table)}
    if "".join(entries.values()) != table:
        sys.exit("{}: LIS_VERSIONS is not in the form this script writes; add the entry by hand".format(VERSIONS_BZL))
    if make_default and version == setting(text, "DEFAULT_LIS_VERSION") and version == setting(text, "LIS_TYPEDEF_PARSER_VERSION") and entries.get(version) == entry:
        print("{} is already the default, and the parser lis_typedef is built on.".format(version))
        return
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
        # The parser moves with the default, and what was tested with the
        # old parser says nothing about the new one.
        text = set_setting(text, "LIS_TYPEDEF_PARSER_VERSION", version)
        text = set_setting(text, "TESTED_WITH_PARSER", [])
    with open(VERSIONS_BZL, "w") as f:
        f.write(text)
    print("Wrote {} to {}{}.".format(version, os.path.relpath(VERSIONS_BZL), ", now the default" if make_default else ""))
    if make_default:
        move_parser(version)
        print("lis_typedef is now built on the {} parser (tools/lis_typedef/Cargo.toml and Cargo.lock).".format(version))
        print("Next: tests/typedef/run.sh and tests/rules/run.sh, then tools/add_lis_version.py {} --tested".format(version))
    else:
        print('Try it: lisette.toolchain(version = "{}") in a MODULE.bazel. A build with it is warned that the pair is untested;'.format(version))
        print("after tests/rules/run.sh passed with it: tools/add_lis_version.py {} --tested".format(version))


def main():
    parser = argparse.ArgumentParser(description="Adds a lis release to lisette/private/versions.bzl.")
    parser.add_argument("version", nargs="?", help="such as 0.13.3")
    parser.add_argument("--latest", action="store_true", help="the newest release on GitHub")
    parser.add_argument("--write", action="store_true", help="edit versions.bzl; without it the entry is printed")
    parser.add_argument("--default", action="store_true", help="with --write: make it the default version, and the version of lis_typedef's parser")
    parser.add_argument("--tested", action="store_true", help="record that the version passed tests/rules/run.sh with the current parser")
    parser.add_argument("--check", action="store_true", help="check that the default compiler, the parser version and the Cargo pins agree")
    args = parser.parse_args()
    if args.check:
        if args.version or args.latest or args.write or args.default or args.tested:
            parser.error("--check goes alone")
        check()
        return
    if bool(args.version) == args.latest:
        parser.error("give a version, or --latest")
    if args.tested:
        if args.latest or args.write or args.default:
            parser.error("--tested takes a version and nothing else")
        mark_tested(args.version.removeprefix("v"))
        return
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
