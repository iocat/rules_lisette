"""Lists the spawns in a Bazel execution log (--execution_log_json_file).

  spawns.py <log> ran <mnemonic>     labels whose action of that kind ran
  spawns.py <log> cached <mnemonic>  labels whose action came from a cache
  spawns.py <log> summary            one line per mnemonic: ran / cached

The log holds the actions Bazel had to execute or look up in the disk cache;
an action satisfied by the local action cache is not in it at all.
"""

import collections
import json
import sys


def spawns(path):
    text = open(path).read()
    decoder = json.JSONDecoder()
    at = 0
    while True:
        while at < len(text) and text[at].isspace():
            at += 1
        if at >= len(text):
            return
        entry, at = decoder.raw_decode(text, at)
        yield entry


def cached(entry):
    return bool(entry.get("cacheHit")) or "cache hit" in entry.get("runner", "")


def main():
    log, mode = sys.argv[1], sys.argv[2]
    entries = list(spawns(log))
    if mode == "summary":
        counts = collections.defaultdict(lambda: [0, 0])
        for entry in entries:
            counts[entry.get("mnemonic", "?")][cached(entry)] += 1
        for mnemonic in sorted(counts):
            print("  %-14s ran %d, cached %d" % (mnemonic, counts[mnemonic][0], counts[mnemonic][1]))
        return
    want_cached = mode == "cached"
    labels = sorted(
        entry.get("targetLabel", "?")
        for entry in entries
        if entry.get("mnemonic") == sys.argv[3] and cached(entry) == want_cached
    )
    print(" ".join(labels))


main()
