"""Release notices must cover the lock even before an artifact exists."""
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class NoticesTests(unittest.TestCase):
    def test_locked_swiftterm_license_is_in_the_distribution(self):
        notices = ROOT / "THIRD-PARTY-NOTICES"
        self.assertTrue(notices.is_file(), "missing third-party notices")
        self.assertIn("Miguel de Icaza", notices.read_text())
        self.assertIn("The xterm.js authors", notices.read_text())
        self.assertIn("Runtime Library Exception", notices.read_text())

    def test_an_unreviewed_pin_fails_before_packaging(self):
        import notices
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "Package.resolved").write_text(json.dumps({"pins": [
                {"identity": "another", "location": "https://example.org/another",
                 "state": {"version": "1.0", "revision": "0"*40}}]}))
            with self.assertRaisesRegex(ValueError, "another"):
                notices.render(root)

    def test_a_second_swift_lock_and_a_cargo_lock_are_checked(self):
        import notices
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "Package.resolved").write_text('{"pins":[]}')
            (root / "bocka").mkdir()
            (root / "bocka/Package.resolved").write_text(json.dumps({"pins": [
                {"identity": "nested", "location": "https://example.org/nested",
                 "state": {"version": "2.0", "revision": "1"*40}}]}))
            with self.assertRaisesRegex(ValueError, "nested"):
                notices.render(root)
            (root / "bocka/Package.resolved").write_text('{"pins":[]}')
            (root / "deshi").mkdir()
            (root / "deshi/Cargo.lock").write_text(
                'version = 4\n[[package]]\nname = "local"\nversion = "1"\n'
                '[[package]]\nname = "unreviewed"\nversion = "1"\nsource = "registry+example"\nchecksum = "abc"\n')
            with self.assertRaisesRegex(ValueError, "unreviewed"):
                notices.render(root)

    def test_the_shipped_deb_must_include_the_full_text(self):
        import notices
        self.assertTrue(notices.matches(b"Dojo\nexample\n", b"example\n"))
        self.assertFalse(notices.matches(b"Dojo\n", b"example\n"))
        self.assertFalse(notices.matches(b"Dojo\nexample\n", b""))

    def test_the_release_and_bundles_enforce_the_check(self):
        self.assertIn("THIRD-PARTY-NOTICES", (ROOT / "Makefile").read_text())
        self.assertIn("THIRD-PARTY-NOTICES", (ROOT / "packaging/linux/make-deb.sh").read_text())
        for workflow in ("ci.yml", "release.yml"):
            self.assertIn("uses: ./.github/actions/deb", (ROOT / ".github/workflows" / workflow).read_text())
        action = (ROOT / ".github/actions/deb/action.yml").read_text()
        verify = action.index("tools/notices.py --deb xyntetik-dojo_amd64.deb")
        self.assertLess(action.index("make linux-deb"), verify)
        self.assertLess(verify, action.index("sudo apt-get install"))
