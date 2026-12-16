"""tools/version.py: the suite's one version, checked and set."""
import importlib.util
import io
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
            files.update({"bocka/packaging/Info.plist": PLIST % plan, "deshi/Cargo.toml": TOML % worker,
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
        self.assertIn("0.3.1 in 6 files", text)

    def test_one_file_that_differs_fails_and_every_place_is_listed(self):
        status, text = self.said(version.check, self.tree(worker="0.1.0"))
        self.assertEqual(status, 1)
        self.assertIn("deshi/Cargo.toml", text)
        self.assertIn("0.1.0", text)
        self.assertIn("packaging/Info.plist", text)

    def test_a_lock_behind_its_package_fails(self):
        status, _ = self.said(version.check, self.tree(lock="0.1.0"))
        self.assertEqual(status, 1)

    def test_a_tree_without_the_components_is_checked_on_what_it_has(self):
        status, text = self.said(version.check, self.tree(components=False))
        self.assertEqual(status, 0, text)
        self.assertIn("2 files", text)
        self.assertIn("not in the tree", text)

    def test_set_writes_every_place_and_nothing_else(self):
        root = self.tree(plan="0.1.0", worker="0.1.0", lock="0.1.0")
        status, text = self.said(version.write, "0.4.0", root)
        self.assertEqual(status, 0, text)
        self.assertIn("0.4.0 in 6 files", text)
        self.assertEqual(open(os.path.join(root, "deshi/Cargo.toml")).read(), TOML % "0.4.0")
        # the other package of the lock, and the other number of the plist, are as they were
        self.assertEqual(open(os.path.join(root, "deshi/Cargo.lock")).read(), LOCK % "0.4.0")
        self.assertEqual(open(os.path.join(root, "bocka/packaging/Info.plist")).read(), PLIST % "0.4.0")
        self.assertIn("PORT = 7777", open(os.path.join(root, "tools/dojo-mcp.py")).read())

    def test_a_version_of_another_form_is_refused_and_nothing_is_written(self):
        root = self.tree()
        status, text = self.said(version.write, "v0.4", root)
        self.assertEqual(status, 2)
        self.assertEqual(self.said(version.check, root)[0], 0)
        self.assertIn("0.3.1", self.said(version.check, root)[1])


if __name__ == "__main__":
    unittest.main()
