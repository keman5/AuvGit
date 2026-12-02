#!/usr/bin/env python3
"""Check desktop and plugin dependency and source-control boundaries."""
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
FRAMEWORKS = {
    "GitCore": {"Foundation", "Darwin", "CryptoKit"},
    "AuvGitLocalization": {"Foundation"},
}
UI_DEPENDENCIES = {"GitCore", "AuvGitLocalization", "SwiftTerm"}
SWIFT_IMPORT = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*import\s+"
                          r"(?:(?:class|enum|func|let|protocol|struct|typealias|var)\s+)?(\w+)")
PLUGIN_IMPORT = re.compile(r"""\b(?:from\s*|import\s*(?:\(\s*)?)['"](\.{1,2}/[^'"]+)['"]""")


def check():
    ignored = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--ignored", "--exclude-per-directory=.gitignore"], cwd=ROOT, text=True
    )
    for path in ignored.split("\0"):
        if path:
            yield f"{path!r} is tracked despite a repository .gitignore rule"

    manifest = subprocess.check_output(["swift", "package", "dump-package"], cwd=ROOT, text=True)
    targets = {target["name"]: target for target in json.loads(manifest)["targets"]}
    for name, permitted in [("AuvGit", UI_DEPENDENCIES), *((name, set()) for name in FRAMEWORKS)]:
        if name not in targets:
            yield f"Swift package is missing target {name}"
            continue
        declared = {details[0] for entry in targets[name]["dependencies"] for details in entry.values()}
        if unexpected := declared - permitted:
            yield f"{name} has unapproved target dependencies: {', '.join(sorted(unexpected))}"

    for name, permitted in FRAMEWORKS.items():
        for source in (ROOT / "Sources" / name).rglob("*.swift"):
            for number, line in enumerate(source.read_text().splitlines(), 1):
                match = SWIFT_IMPORT.match(line)
                if match and match[1] not in permitted:
                    yield f"{source.relative_to(ROOT)}:{number} imports {match[1]} outside the {name} boundary"

    plugin = ROOT / "plugins" / "auvgit"
    for source_name, other_name in [("ui", "src"), ("src", "ui")]:
        other = (plugin / other_name).resolve()
        for source in (plugin / source_name).rglob("*.mjs"):
            for match in PLUGIN_IMPORT.finditer(source.read_text()):
                imported = (source.parent / match[1]).resolve()
                if imported.is_relative_to(other):
                    yield f"{source.relative_to(ROOT)} imports {match[1]} across the MCP boundary"


if __name__ == "__main__":
    violations = list(check())
    if violations:
        print("\n".join(violations), file=sys.stderr)
        sys.exit(1)
    print("Architecture boundaries passed")
