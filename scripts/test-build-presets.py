#!/usr/bin/env python3
"""Exercise build dispatch with stubbed commands and no application installation."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("build.sh")
START = "python3 scripts/check-localizations.py\nrm -rf"


class BuildPresetTests(unittest.TestCase):
    def run_dispatch(self, flag, **overrides):
        # The preamble ends immediately before package/build side effects.
        script, marker, _ = SCRIPT.read_text().partition(START)
        self.assertTrue(marker)
        with tempfile.TemporaryDirectory() as directory:
            script_path = Path(directory, "build.sh")
            script_path.write_text(script.replace('cd "${0:A:h:h}"', "")
                .replace("caffeinate -di -w $$ &", "true &")
                .replace("go clean -cache", "true")
                + '\nprintf "%s\\n" "INSTALL:${INSTALL_APP}"\n')
            stub = """
function swift() { command python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@"; }
function python3() { print -r -- "$*"; }
source "$1" "$2"
"""
            return subprocess.run(["/bin/zsh", "-f", "-c", stub, "preset-fixture", script_path, flag],
                env={**os.environ, **overrides}, text=True, capture_output=True)

    def test_every_advertised_test_dispatches_to_exactly_one_swift_test(self):
        help_result = self.run_dispatch("--help")
        self.assertEqual(help_result.returncode, 0, help_result.stderr)
        flags = [line for line in help_result.stdout.splitlines() if line.startswith("--test-")]
        self.assertGreater(len(flags), 0)
        self.assertEqual(len(flags), len(set(flags)))
        for flag in flags:
            with self.subTest(flag=flag):
                result = self.run_dispatch(flag)
                self.assertEqual(result.returncode, 0, result.stderr)
                commands = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("[")]
                self.assertEqual(len(commands), 1)
                self.assertEqual(commands[0][:3], ["test", "--build-system", "native"])
                self.assertIn("--filter", commands[0])
                self.assertNotIn("INSTALL:", result.stdout)

    def test_localization_runs_preflight_and_release_preserves_override_and_skip(self):
        result = self.run_dispatch("--test-localizations")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[0], "scripts/check-localizations.py")
        result = self.run_dispatch("--test-history-interactions", AUVGIT_HISTORY_INTERACTION_FILTER="ExampleTests|OtherTests")
        self.assertEqual(result.returncode, 0, result.stderr)
        arguments = json.loads(result.stdout)
        self.assertEqual(arguments[3:7], ["-c", "release", "--filter", "ExampleTests|OtherTests"])
        self.assertEqual(arguments[7], "--skip")
        self.assertIn("LogWindowSelectionFocusTests", arguments[8].split("|"))

    def test_build_install_modes_and_invalid_flag(self):
        self.assertEqual(self.run_dispatch("").stdout.splitlines(), ["INSTALL:true"])
        self.assertEqual(self.run_dispatch("--no-install").stdout.splitlines(), ["INSTALL:false"])
        result = self.run_dispatch("--unknown")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Usage:", result.stderr)
        self.assertNotIn("INSTALL:", result.stdout)


if __name__ == "__main__":
    unittest.main()
