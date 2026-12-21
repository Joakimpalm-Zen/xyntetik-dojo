"""tools/version.py: the suite's one version, checked and set."""
import importlib.util
import io
from pathlib import Path
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("version", os.path.join(HERE, "version.py"))
version = importlib.util.module_from_spec(spec)
spec.loader.exec_module(version)

PLIST = """<plist version="1.0"><dict>
    <key>CFBundleShortVersionString</key>
    <string>%s</string>
    <key>CFBundleVersion</key>
    <string>7</string>
</dict></plist>
"""
TOML = '[package]\nname = "xyntetik-deshi"\nversion = "%s"\nedition = "2021"\n\n[dependencies]\nserde = { version = "1.0" }\n'
LOCK = ('[[package]]\nname = "serde"\nversion = "1.0.200"\n\n[[package]]\nname = "xyntetik-deshi"\nversion = "%s"\n'
        'dependencies = [\n "serde",\n]\n')


class VersionTests(unittest.TestCase):
    def tree(self, dojo="0.3.1", command="0.3.1", plan="0.3.1", worker="0.3.1", lock="0.3.1", components=True):
        root = tempfile.mkdtemp(prefix="version-test-")
        self.addCleanup(lambda: __import__("shutil").rmtree(root, ignore_errors=True))
        files = {"packaging/Info.plist": PLIST % dojo, "tools/dojo-mcp.py": 'import sys\nVERSION = "%s"\nPORT = 7777\n' % command}
        if components:
            files.update({"dojo-runner/Cargo.toml": TOML.replace("xyntetik-deshi", "dojo-runner") % worker,
                          "dojo-runner/Cargo.lock": LOCK.replace("xyntetik-deshi", "dojo-runner") % lock,
                          "bocka/packaging/Info.plist": PLIST % plan, "deshi/Cargo.toml": TOML % worker,
                          "deshi/Cargo.lock": LOCK % lock,
                          "bocka/Sources/BockaCore/Version.swift": 'public enum BockaVersion {\n    public static let current = "%s"\n}\n' % plan})
        for path, text in files.items():
            os.makedirs(os.path.dirname(os.path.join(root, path)), exist_ok=True)
            with open(os.path.join(root, path), "w") as f:
                f.write(text)
        return root

    def said(self, call, *arguments):
        out = io.StringIO()
        return call(*arguments, out=out), out.getvalue()

    def test_files_that_agree_pass_and_the_version_is_said(self):
        status, text = self.said(version.check, self.tree())
        self.assertEqual(status, 0, text)
        self.assertIn("0.3.1 in 8 files", text)

    def test_one_file_that_differs_fails_and_every_place_is_listed(self):
        status, text = self.said(version.check, self.tree(worker="0.1.0"))
        self.assertEqual(status, 1)
        self.assertIn("deshi/Cargo.toml", text)
        self.assertIn("0.1.0", text)
        self.assertIn("packaging/Info.plist", text)

    def test_a_lock_behind_its_package_fails(self):
        status, _ = self.said(version.check, self.tree(lock="0.1.0"))
        self.assertEqual(status, 1)

    def test_runner_control_and_lock_follow_the_suite(self):
        for file in ("dojo-runner/Cargo.toml", "dojo-runner/Cargo.lock"):
            root = self.tree()
            p = Path(root, file)
            p.write_text(p.read_text().replace("0.3.1", "0.1.0"))
            self.assertEqual(self.said(version.check, root)[0], 1)
            self.assertEqual(self.said(version.write, "0.4.0", root)[0], 0)
            self.assertIn('name = "dojo-runner"\nversion = "0.4.0"', p.read_text())

    def test_missing_component_fails_before_any_rewrite(self):
        root = self.tree()
        Path(root, "deshi/Cargo.lock").unlink()
        self.assertEqual(self.said(version.check, root)[0], 1)
        self.assertEqual(self.said(version.write, "0.4.0", root)[0], 1)
        self.assertEqual(Path(root, "packaging/Info.plist").read_text(), PLIST % "0.3.1")

    def test_launchers_display_dojo(self):
        import plistlib
        root = Path(HERE).parent
        info = plistlib.loads((root / "packaging/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleDisplayName"], "Dojo")
        for script in ("make-deb.sh", "install.sh"):
            self.assertIn("Name=Dojo", (root / "packaging/linux" / script).read_text().splitlines())

    def test_tag_publishes_only_the_checked_artifacts(self):
        root = Path(HERE).parent
        flow = (root / ".github/workflows/release.yml").read_text()
        self.assertIn("make linux-release-check REQUIRED=1", flow)
        self.assertIn("sha256sum -c SHA256SUMS", flow)
        self.assertIn("needs: [build, verify]", flow)
        self.assertNotIn("--clobber", flow)

    def test_upgrade_uses_the_previous_package_and_checks_user_data(self):
        root = Path(HERE).parent
        flow = (root / ".github/workflows/release.yml").read_text()
        self.assertIn("releases/assets/903435873", flow)
        self.assertIn("b9291b833d6a0b82f7b97a688409b722dbbac6ccb1aaad443a89af1b1c555092  previous.deb", flow)
        self.assertIn('dpkg --compare-versions "$candidate" gt "$old"', flow)
        self.assertIn('cmp /tmp/before-panes.json "$HOME/.dojo/panes.json"', flow)
        self.assertIn("sha256sum --check previous.sha256", flow)
        self.assertIn("cmp /tmp/before.toml", flow)
        self.assertIn("dpkg-query -W", flow)
        self.assertIn("test -x /usr/bin/bocka-relay", flow)

    def test_set_writes_every_place_and_nothing_else(self):
        root = self.tree(plan="0.1.0", worker="0.1.0", lock="0.1.0")
        status, text = self.said(version.write, "0.4.0", root)
        self.assertEqual(status, 0, text)
        self.assertIn("0.4.0 in 8 files", text)
        self.assertEqual(Path(root, "deshi/Cargo.toml").read_text(), TOML % "0.4.0")
        # the other package of the lock, and the other number of the plist, are as they were
        self.assertEqual(Path(root, "deshi/Cargo.lock").read_text(), LOCK % "0.4.0")
        self.assertEqual(Path(root, "bocka/packaging/Info.plist").read_text(), PLIST % "0.4.0")
        self.assertIn("PORT = 7777", Path(root, "tools/dojo-mcp.py").read_text())

    def test_a_version_of_another_form_is_refused_and_nothing_is_written(self):
        root = self.tree()
        status, text = self.said(version.write, "v0.4", root)
        self.assertEqual(status, 2)
        self.assertEqual(self.said(version.check, root)[0], 0)
        self.assertIn("0.3.1", self.said(version.check, root)[1])


if __name__ == "__main__":
    unittest.main()
