#!/usr/bin/env python3
"""Regenerates KubeDeprecations+Generated.swift from the lifecycle files of a Kubernetes release.

    python3 -I scripts/gen-kube-deprecations.py v1.39.0

The newest stable tag is named by https://dl.k8s.io/release/stable.txt. The files are downloaded and read as text; nothing in
them is run. The hand-written table (from the migration guide) covers removals up to GUIDE_THROUGH and wins there; this script
emits the later ones and prints where the two sources differ. Alpha versions are left out: they are off by default.
Rows already generated are kept when their type has left the source tree, so history is not lost.
"""
import json
import pathlib
import re
import sys
import tempfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor

GUIDE_THROUGH = 32
ROOT = pathlib.Path(__file__).resolve().parent.parent
DRYDOCK = ROOT / "Packages/WheelhouseKit/Sources/WheelhouseKit/Drydock"
GENERATED = DRYDOCK / "KubeDeprecations+Generated.swift"
LIFECYCLE = "zz_generated.prerelease-lifecycle.go"
TREES = ("staging/src/k8s.io/api/", "staging/src/k8s.io/apiextensions-apiserver/pkg/apis/",
         "staging/src/k8s.io/apiextensions-api/pkg/apis/", "staging/src/k8s.io/kube-aggregator/pkg/apis/")
SAFE = re.compile(r"[A-Za-z0-9./-]*\Z")


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "kube-deprecations-generator"})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read(32 * 1024 * 1024).decode("utf-8")


def safe(text):
    """Only names go into Swift source."""
    if not SAFE.match(text) or len(text) > 120:
        sys.exit("unexpected name in the source: %r" % text)
    return text


def download(tag, directory):
    tree = json.loads(fetch("https://api.github.com/repos/kubernetes/kubernetes/git/trees/%s?recursive=1" % tag))
    if tree.get("truncated"):
        sys.exit("the file list is truncated")
    paths = [e["path"] for e in tree["tree"] if e["path"].startswith(TREES) and e["path"].endswith("/" + LIFECYCLE)]
    if not paths:
        sys.exit("no lifecycle files at " + tag)

    def one(number, path, kind, source):
        target = directory / ("%d.%s.txt" % (number, kind))
        target.write_text(fetch("https://raw.githubusercontent.com/kubernetes/kubernetes/%s/%s" % (tag, source)))
        return target

    with ThreadPoolExecutor(max_workers=8) as pool:
        files = [(path.split("/")[-2], pool.submit(one, number, path, "lifecycle", path),
                  pool.submit(one, number, path, "register", path[: -len(LIFECYCLE)] + "register.go"))
                 for number, path in enumerate(paths)]
    return [(version, lifecycle.result(), register.result()) for version, lifecycle, register in files]


def parse(files):
    """{(group, version, kind): {"Deprecated": minor, "Removed": minor, "Replacement": (group, version, kind)}}"""
    types = {}
    for version, lifecycle, register in files:
        group = re.search(r'GroupName\s*=\s*"([^"]*)"', register.read_text()).group(1)
        body_pattern = r"func \(in \*(\w+)\) APILifecycle(\w+)\(\)[^{]*\{\n(.*?)\n\}"
        for kind, name, body in re.findall(body_pattern, lifecycle.read_text(), re.S):
            entry = types.setdefault((safe(group), safe(version), safe(kind)), {})
            release = re.search(r"return (\d+), (\d+)", body)
            if release and release.group(1) == "1":
                entry[name] = int(release.group(2))
            gvk = re.search(r'Group: "([^"]*)", Version: "([^"]*)", Kind: "([^"]*)"', body)
            if gvk:
                entry[name] = tuple(safe(part) for part in gvk.groups())
    return {key: value for key, value in types.items() if not (key[2].endswith("List") and key[:2] + (key[2][:-4],) in types)}


def api_version(group, version):
    return "%s/%s" % (group, version) if group else version


def guide_rows():
    text = (DRYDOCK / "KubeDeprecations.swift").read_text()
    shared = {"flow": ["FlowSchema", "PriorityLevelConfiguration"]}
    rows = {}
    pattern = r'add\("([^"]+)", (\[[^\]]*\]|flow),\s+deprecated: (\d+), removed: (\d+),\s+to: ("[^"]*"|nil)'
    for version, kinds, deprecated, removed, replacement in re.findall(pattern, text):
        for kind in shared.get(kinds) or re.findall(r'"(\w+)"', kinds):
            rows[(version, kind)] = (int(deprecated), int(removed), None if replacement == "nil" else replacement.strip('"'))
    return rows


def old_rows():
    rows = {}
    if GENERATED.exists():
        pattern = r'row\("([^"]+)", "(\w+)", deprecated: (\d+|nil), removed: (\d+), to: ("[^"]*"|nil)(?:, note: "([^"]*)")?\)'
        for version, kind, deprecated, removed, replacement, note in re.findall(pattern, GENERATED.read_text()):
            rows[(version, kind)] = (None if deprecated == "nil" else int(deprecated), int(removed),
                                     None if replacement == "nil" else replacement.strip('"'), note)
    return rows


def generated_rows(types):
    rows = {}
    for (group, version, kind), entry in types.items():
        if "alpha" in version or entry.get("Removed", 0) <= GUIDE_THROUGH:
            continue
        note = ""
        replacement = entry.get("Replacement")
        if replacement:
            replacement = api_version(replacement[0], replacement[1])
        else:
            stable = [v for v in ("v2", "v1") if v != version and (group, v, kind) in types and "Removed" not in types[(group, v, kind)]]
            if stable:
                replacement = api_version(group, stable[0])
                note = "The source names no replacement; %s serves the same kind." % replacement
        rows[(api_version(group, version), kind)] = (entry.get("Deprecated"), entry["Removed"], replacement, note)
    return rows


def compare(types):
    guide = guide_rows()
    source = {(api_version(g, v), k): e for (g, v, k), e in types.items() if "Removed" in e and "alpha" not in v}
    for key in sorted(guide):
        deprecated, removed, replacement = guide[key]
        entry = source.get(key)
        if entry is None:
            print("guide only:", *key)
            continue
        named = entry.get("Replacement")
        named = api_version(named[0], named[1]) if named else None
        for label, a, b in (("deprecated", deprecated, entry.get("Deprecated")), ("removed", removed, entry["Removed"]),
                            ("replacement", replacement, named)):
            if a != b:
                print("differs: %s %s %s: guide %s, lifecycle %s" % (key[0], key[1], label, a, b))
    for key in sorted(source):
        if key not in guide and source[key]["Removed"] <= GUIDE_THROUGH:
            print("lifecycle only, left out (removed 1.%d): %s %s" % (source[key]["Removed"], *key))


def swift(tag, minor, rows):
    def quoted(value):
        return "nil" if value is None else '"%s"' % value

    lines = ["// Generated by scripts/gen-kube-deprecations.py. Do not edit by hand.", "",
             "extension KubeDeprecations {",
             "    /// The tag of kubernetes/kubernetes whose `%s` files gave the rows below." % LIFECYCLE,
             '    public static let lifecycleTag = "%s"' % tag,
             "    /// The release those files came from. For a later target the list is only what is announced so far.",
             "    public static let knownThrough = MinorVersion(1, %d)" % minor, "",
             "    static let lifecycleRows: [DeprecatedAPI] = ["]
    for (version, kind), (deprecated, removed, replacement, note) in sorted(rows.items(), key=lambda r: (r[1][1], r[0])):
        lines.append('        row("%s", "%s", deprecated: %s, removed: %d, to: %s%s),'
                     % (version, kind, "nil" if deprecated is None else deprecated, removed, quoted(replacement),
                        ', note: "%s"' % note if note else ""))
    lines += ["    ]", "",
              "    private static func row(_ apiVersion: String, _ kind: String, deprecated: Int?, removed: Int, to replacement: String?,",
              '                            note: String = "") -> DeprecatedAPI {',
              "        DeprecatedAPI(apiVersion: apiVersion, kind: kind, deprecatedIn: deprecated.map { MinorVersion(1, $0) },",
              "                      removedIn: MinorVersion(1, removed), replacement: replacement, note: note)",
              "    }", "}"]
    return "\n".join(lines) + "\n"


def main():
    if len(sys.argv) != 2 or not re.match(r"v1\.\d+\.\d+\Z", sys.argv[1]):
        sys.exit(__doc__)
    tag = sys.argv[1]
    minor = int(tag.split(".")[1])
    with tempfile.TemporaryDirectory() as directory:
        types = parse(download(tag, pathlib.Path(directory)))
    compare(types)
    rows = generated_rows(types)
    for key, value in old_rows().items():
        if key not in rows:
            if value[1] <= minor:
                rows[key] = value
                print("kept, no longer in the tree:", *key)
            else:
                print("dropped, check by hand (announced for 1.%d, gone from the tree):" % value[1], *key)
    GENERATED.write_text(swift(tag, minor, rows))
    print("%d rows written to %s" % (len(rows), GENERATED.relative_to(ROOT)))


if __name__ == "__main__":
    main()
