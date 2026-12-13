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



# 400-line hard limit for Swift files (docs/architecture/refactor-plan.md).
# Baseline entries are pre-existing violations scheduled for splitting in
# later refactor phases; the set may only shrink, never grow.
LINE_LIMIT = 400
LINE_LIMIT_BASELINE = {
}


def line_limit_violations():
    for base in ("Sources", "Tests"):
        for source in (ROOT / base).rglob("*.swift"):
            rel = str(source.relative_to(ROOT))
            count = len(source.read_text().splitlines())
            if count > LINE_LIMIT and rel not in LINE_LIMIT_BASELINE:
                yield f"{rel} has {count} lines, over the {LINE_LIMIT}-line limit; split by responsibility"
            elif count <= LINE_LIMIT and rel in LINE_LIMIT_BASELINE:
                yield f"{rel} is within the line limit; remove it from LINE_LIMIT_BASELINE"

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
    yield from line_limit_violations()

    # Phase 2 gate: the UI layer must not assemble git commands. Typed
    # GitCore queries replace workflowRead; keep it unreachable from UI.
    for source in (ROOT / "Sources" / "AuvGit").rglob("*.swift"):
        for number, line in enumerate(source.read_text().splitlines(), 1):
            if "workflowRead" in line:
                yield f"{source.relative_to(ROOT)}:{number} uses workflowRead in the UI layer; add a typed GitCore query instead"

    # Settings gate: persisted keys live in the SettingsStore registry.
    # Outside Sources/AuvGit/Settings, direct defaults access and
    # @AppStorage are banned; the only exception is a `defaults:` /
    # `commitHistoryDefaults:` injection parameter, which the callee wraps
    # in a SettingsStore immediately. GitCore and AuvGitLocalization keep
    # single-file registries of their own (they cannot depend on AuvGit),
    # so the gate covers the AuvGit target only.
    injection = re.compile(r"\b(?:commitHistoryDefaults|defaults): UserDefaults\b")
    for source in (ROOT / "Sources" / "AuvGit").rglob("*.swift"):
        if "Settings" in source.relative_to(ROOT).parts:
            continue
        for number, line in enumerate(source.read_text().splitlines(), 1):
            if "@AppStorage" in line:
                yield f"{source.relative_to(ROOT)}:{number} uses @AppStorage; bind @SettingsValue(SettingsKeys.<key>) instead"
            elif "UserDefaults" in line and not injection.search(line):
                yield f"{source.relative_to(ROOT)}:{number} accesses UserDefaults directly; register the key in SettingsKeys and go through SettingsStore"


GIT_ARGUMENT_LITERAL = re.compile(r'"--[a-z][a-z0-9-]*')
WORKFLOW_READ_CALL = re.compile(r"workflowRead\s*\(\s*\[")


def metrics():
    """Refactor baseline metrics (docs/architecture/refactor-plan.md).

    Informational only: never affects the boundary check's exit code.
    Counts are textual, matching the grep-based baseline in the plan.
    """
    sources = ROOT / "Sources"
    swift_files = sorted(sources.rglob("*.swift"))
    line_counts = {f: len(f.read_text().splitlines()) for f in swift_files}
    print(f"sources: {len(swift_files)} swift files, {sum(line_counts.values())} lines")

    ui_files = sorted((sources / "AuvGit").rglob("*.swift"))
    workflow_reads = {}
    argument_literals = {}
    published = {}
    for source in ui_files:
        body = source.read_text()
        rel = str(source.relative_to(ROOT))
        if count := body.count("workflowRead"):
            workflow_reads[rel] = count
        if count := len(WORKFLOW_READ_CALL.findall(body)) + len(GIT_ARGUMENT_LITERAL.findall(body)):
            argument_literals[rel] = count
        if count := body.count("@Published"):
            published[rel] = count
    print(f"ui workflowRead: {sum(workflow_reads.values())} in {len(workflow_reads)} files")
    for rel, count in sorted(workflow_reads.items(), key=lambda item: -item[1]):
        print(f"  {count:3} {rel}")
    print(f"ui git argument literals (workflowRead([...]) calls + \"--flag\" strings): "
          f"{sum(argument_literals.values())} in {len(argument_literals)} files")
    for rel, count in sorted(argument_literals.items(), key=lambda item: -item[1])[:10]:
        print(f"  {count:3} {rel}")
    print(f"ui @Published: {sum(published.values())} in {len(published)} files")
    for rel, count in sorted(published.items(), key=lambda item: -item[1])[:5]:
        print(f"  {count:3} {rel}")

    print("largest files:")
    for source, count in sorted(line_counts.items(), key=lambda item: -item[1])[:10]:
        print(f"  {count:5} {source.relative_to(ROOT)}")

    manifest = subprocess.check_output(["swift", "package", "dump-package"], cwd=ROOT, text=True)
    print("module dependencies:")
    for target in sorted(json.loads(manifest)["targets"], key=lambda t: t["name"]):
        declared = sorted({details[0] for entry in target["dependencies"] for details in entry.values()})
        print(f"  {target['name']} ({target['type']}): {', '.join(declared) or '-'}")


if __name__ == "__main__":
    if "--metrics" in sys.argv[1:]:
        metrics()
        sys.exit(0)
    violations = list(check())
    if violations:
        print("\n".join(violations), file=sys.stderr)
        sys.exit(1)
    print("Architecture boundaries passed")
