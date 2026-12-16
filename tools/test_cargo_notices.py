"""Small registry archives exercise the same checks as cargo fetch."""
import hashlib
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest

import notices


class CargoNotices(unittest.TestCase):
    def setUp(self):
        import cargo_notices as cargo
        self.cargo = cargo
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.cache = self.root / "cache"
        (self.cache / "index").mkdir(parents=True)
        self.base = self.root / "packaging/notices"
        self.base.mkdir(parents=True)
        (self.base / "cargo-licenses.json").write_bytes(
            (notices.ROOT / "packaging/notices/cargo-licenses.json").read_bytes())
        (self.root / "Package.resolved").write_text('{"pins":[]}')
        (self.root / notices.RUNTIME).write_text("runtime")
        self.lock = self.root / "deshi/Cargo.lock"
        self.lock.parent.mkdir()
        self.archive = self.cache / "index/demo-1.0.0.crate"
        self.mit = (notices.ROOT / "packaging/notices/swiftterm.license").read_text()
        self.files = {"LICENSE-MIT": self.mit, "LICENSE-APACHE": (notices.ROOT / "LICENSE").read_text(),
                      "nested/NOTICE": "nested attribution", "UNLICENSE": "additional text"}

    def crate(self, expression="MIT OR Apache-2.0", files=None):
        data = dict(self.files if files is None else files)
        data["Cargo.toml"] = f'[package]\nname="demo"\nversion="1.0.0"\nlicense="{expression}"\n'
        with tarfile.open(self.archive, "w:gz") as archive:
            for path, text in data.items():
                member = tarfile.TarInfo("demo-1.0.0/" + path)
                member.size = len(text.encode())
                archive.addfile(member, io.BytesIO(text.encode()))
        sha = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.lock.write_text('version=4\n[[package]]\nname="demo"\nversion="1.0.0"\n'
                             'source="registry+https://github.com/rust-lang/crates.io-index"\n'
                             f'checksum="{sha}"\n')

    def check(self, update=False):
        self.cargo.sync(self.root, self.lock, self.cache, update)

    def test_round_trip_checks_the_archive_and_the_carried_text(self):
        self.crate()
        with self.assertRaisesRegex(ValueError, "demo"):
            notices.render(self.root)
        self.check(True)
        self.check()
        data = notices.render(self.root)
        for text in (b"MIT OR Apache-2.0", b"selected MIT", b"nested attribution", b"additional text"):
            self.assertIn(text, data)
        path = next((self.base / "cargo").glob("*.txt"))
        path.write_text("changed")
        with self.assertRaisesRegex(ValueError, "digest"):
            notices.render(self.root)
        with self.assertRaises(ValueError):
            self.check()
        self.archive.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.check(True)

    def test_choice_and_licence_are_mandatory(self):
        for expression, error in [("GPL-3.0-only", "accepted"), ("MIT OR ISC", "choice"),
                                  ("MIT OR GPL-3.0-only", "choice"), ("", "license")]:
            with self.subTest(expression=expression):
                self.crate(expression)
                with self.assertRaisesRegex(ValueError, error):
                    self.check(True)
        for files in ({}, {"NOTICE": "by someone"}, {"LICENSE": ""}, {"LICENSE": "unrelated text"},
                      {"LICENSE-APACHE": self.files["LICENSE-APACHE"]}):
            self.crate(files=files)
            with self.assertRaisesRegex(ValueError, "text"):
                self.check(True)

    def test_mismatched_selection_and_omitted_file_fail(self):
        self.crate()
        self.check(True)
        path = self.base / "cargo.json"
        catalog = json.loads(path.read_text())
        entry = next(iter(catalog.values()))
        entry["selected"] = "Apache-2.0"
        path.write_text(json.dumps(catalog))
        with self.assertRaises(ValueError):
            notices.render(self.root)
        entry["selected"] = "MIT"
        del entry["files"]["nested/NOTICE"]
        path.write_text(json.dumps(catalog))
        with self.assertRaisesRegex(ValueError, "catalog"):
            self.check()

    def test_missing_licence_cannot_borrow_another_crates_exception(self):
        self.crate("BSL-1.0", {})
        with self.assertRaisesRegex(ValueError, "text"):
            self.check(True)
        self.crate("MIT OR Apache-2.0 OR LGPL-2.1-or-later", {"AUTHORS": self.mit})
        self.check(True)
        self.assertIn(b"selected MIT", notices.render(self.root))

    def test_compound_requires_both_texts_and_a_parenthesized_choice(self):
        self.crate("(MIT OR Apache-2.0) AND Unicode-3.0")
        with self.assertRaisesRegex(ValueError, "Unicode-3.0"):
            self.check(True)
        with self.assertRaisesRegex(ValueError, "choice"):
            self.cargo.select(json.loads((self.base / "cargo-licenses.json").read_text()),
                              "MIT OR Apache-2.0 AND Unicode-3.0")

    def test_policy_removal_blocks_distribution_and_covered_source_is_named(self):
        base = notices.ROOT / self.cargo.BASE
        catalog = json.loads((base / "cargo.json").read_text())
        entry = next(v for v in catalog.values() if v["license"] == "MPL-2.0")
        license_text = (base / "cargo" / (entry["files"]["LICENSE.txt"] + ".txt")).read_text()
        self.crate("MPL-2.0", {"LICENSE.txt": license_text})
        self.check(True)
        self.assertIn(b"https://crates.io/api/v1/crates/demo/1.0.0/download", notices.render(self.root))
        path = self.base / "cargo-licenses.json"
        policy = json.loads(path.read_text())
        del policy["accepted"]["MPL-2.0"]
        path.write_text(json.dumps(policy))
        with self.assertRaisesRegex(ValueError, "accepted"):
            notices.render(self.root)
        with self.assertRaisesRegex(ValueError, "accepted"):
            self.check(True)

    def test_licence_exception_is_bound_to_the_upstream_archive(self):
        cargo = self.cargo
        key = f"{cargo.REGISTRY}/clipboard-win@5.5.0#{cargo.ARCHIVE}"
        catalog = json.loads((notices.ROOT / cargo.BASE / "cargo.json").read_text())
        self.assertEqual(catalog[key]["files"], {"LICENSE (upstream)": cargo.BOOST})
        path = notices.ROOT / cargo.BASE / "cargo" / (cargo.BOOST + ".txt")
        self.assertEqual(cargo.digest(path.read_bytes()), cargo.BOOST)
