#!/usr/bin/env python3
"""Check packaging and installation commands without installing an app."""
from pathlib import Path
import subprocess
import tempfile
import unittest


class BuildAppInstallTests(unittest.TestCase):
    def test_packaging_uses_available_disk_image_tool(self):
        script = Path(__file__).with_name("build.sh").read_text()
        package = script[script.index('if diskutil image create from --help'):script.index('print "Packaged $DMG"')]
        for supported in (True, False):
            with self.subTest(supported=supported):
                stub = f'''
set -euo pipefail
DMG_ROOT="/tmp/source folder"
DMG="/tmp/AuvGit.dmg"
function diskutil() {{
  if [[ "$*" == *--help ]]; then return {0 if supported else 1}; fi
  print -r -- "diskutil:$*"
}}
function hdiutil() {{ print -r -- "hdiutil:$*"; }}
'''
                result = subprocess.run(["/bin/zsh", "-f", "-c", stub + package], text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                if supported:
                    self.assertEqual(result.stdout.strip(), "diskutil:image create from --format UDZO --volumeName AuvGit /tmp/source folder /tmp/AuvGit.dmg")
                else:
                    self.assertEqual(result.stdout.strip(), "hdiutil:create -volname AuvGit -srcfolder /tmp/source folder -ov -format UDZO /tmp/AuvGit.dmg")

    def test_icon_compiler_receives_the_absolute_repository_path(self):
        script = Path(__file__).with_name("build.sh").read_text()
        compile_icon = script[script.index("xcrun actool "):script.index('swift build "${build_system_args[@]}" -c release')]
        stub = '''
set -euo pipefail
ICON_BUILD_DIR="$PWD"
function xcrun() {
  [[ "$1" == actool && "$2" == "$PWD/Resources/AppIcon.icon" ]]
  print asset > "$ICON_BUILD_DIR/Assets.car"
}
'''
        with tempfile.TemporaryDirectory(prefix="AuvGit build ") as directory:
            result = subprocess.run(["/bin/zsh", "-f", "-c", stub + compile_icon], cwd=directory,
                                    text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_installation_stops_on_failure_and_can_be_skipped(self):
        script = Path(__file__).with_name("build.sh").read_text()
        install = script[script.index('touch "$APP/Contents/Resources"'):]
        for enabled, quit_status, verify_status in [
            (True, 0, 0), (False, 0, 0), (True, 1, 0), (True, 0, 1)
        ]:
            with self.subTest(enabled=enabled, quit=quit_status, verify=verify_status):
                stub = f'''
set -euo pipefail
APP=/tmp/AuvGit-build-test.app
ICON_BUILD_DIR=/tmp/AuvGit-build-test-icon
INSTALL_APP={str(enabled).lower()}
AUVGIT_LAUNCH_AFTER_BUILD=1
function codesign() {{
  print "CALL:codesign $*"
  if [[ "$1" == --verify ]]; then return {verify_status}; fi
}}
function touch() {{ :; }}
function swift() {{
  if [[ "$1" == package ]]; then print CALL:package-clean; return 0; fi
  cat >/dev/null
  if [[ "$#" == 3 ]]; then print CALL:quit; return {quit_status}; fi
  print CALL:legacy-cleanup
}}
function mkdir() {{ :; }}
function ln() {{ :; }}
function diskutil() {{ if [[ "$*" == *--help ]]; then return 0; fi; print CALL:package; }}
function ditto() {{ print "CALL:copy $*"; }}
function rm() {{ print "CALL:remove $*"; }}
function cmp() {{ print "CALL:compare $*"; }}
function open() {{ print "CALL:open $*"; }}
'''
                result = subprocess.run(["/bin/zsh", "-f", "-c", stub + install], text=True, capture_output=True)
                success = enabled and quit_status == 0 and verify_status == 0
                self.assertEqual(result.returncode, int(enabled and not success), result.stderr)
                self.assertEqual("CALL:copy /tmp/AuvGit-build-test.app /Applications/AuvGit.app" in result.stdout, success)
                self.assertEqual("CALL:remove -rf -- /Applications/AuvGit.app" in result.stdout, success)
                self.assertEqual("CALL:compare" in result.stdout, success)
                self.assertEqual("CALL:open -g /Applications/AuvGit.app" in result.stdout, success)
                self.assertIn("CALL:package", result.stdout)
                if success:
                    self.assertLess(result.stdout.index("CALL:quit"), result.stdout.index("CALL:remove"))
                    self.assertLess(result.stdout.index("CALL:compare"), result.stdout.index("CALL:open"))
                    self.assertIn("Installed /Applications/AuvGit.app", result.stdout)


if __name__ == "__main__":
    unittest.main()
