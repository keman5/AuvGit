#!/usr/bin/env python3
"""Check desktop and plugin dependency and source-control boundaries."""
from graphlib import CycleError, TopologicalSorter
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


def plugin_violations(plugin):
    plugin = plugin.resolve()
    roots = [plugin / name for name in ("src", "ui")]
    modules = sorted(source for root in roots for source in root.rglob("*.mjs"))
    dependencies = {
        module: {
            (module.parent / match[1]).resolve()
            for match in PLUGIN_IMPORT.finditer(module.read_text())
        }
        for module in modules
    }
    for module, imports in dependencies.items():
        for other_root in roots:
            if module.is_relative_to(other_root):
                continue
            for imported in sorted(imports):
                if imported.is_relative_to(other_root):
                    yield f"{module.relative_to(plugin)} imports {imported.relative_to(plugin)} across the MCP boundary"
    graph = {module: sorted(imports & dependencies.keys()) for module, imports in dependencies.items()}
    try:
        TopologicalSorter(graph).prepare()
    except CycleError as error:
        cycle = " -> ".join(str(module.relative_to(plugin)) for module in error.args[1])
        yield f"Plugin import cycle: {cycle}"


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

    yield from plugin_violations(ROOT / "plugins" / "auvgit")


if __name__ == "__main__":
    violations = list(check())
    if violations:
        print("\n".join(violations), file=sys.stderr)
        sys.exit(1)
    print("Architecture boundaries passed")
