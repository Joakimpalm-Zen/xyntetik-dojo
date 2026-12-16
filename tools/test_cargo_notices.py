"""Small registry archives exercise the same checks as cargo fetch."""
from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock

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
        (self.lock.parent / "Cargo.toml").write_text("[package]\nname='app'\n")
        self.runtime = b"Rust library notice\n"
        tree = mock.patch.object(cargo, "tree", return_value={"demo@1.0.0"})
        library = mock.patch.object(cargo, "rust_library", return_value=("1.2.3", self.runtime))
        self.tree, self.library = tree.start(), library.start()
        self.addCleanup(tree.stop)
        self.addCleanup(library.stop)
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
        with self.assertRaisesRegex(ValueError, "target resolution"):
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

    def test_only_linked_pins_need_text_and_all_release_targets_count(self):
        self.crate()
        with self.lock.open("a") as out:
            for name in ("builder", "android"):
                out.write(f'[[package]]\nname="{name}"\nversion="1"\nsource="{self.cargo.REGISTRY}"\n'
                          f'checksum="{"0"*64}"\n')

        def tree(lock, target, edges):
            names = {"demo@1.0.0"} if target == "aarch64-apple-darwin" else set()
            return names if edges == "normal,no-proc-macro" else names | {"builder@1"}

        self.tree.side_effect = tree
        log = io.StringIO()
        with redirect_stdout(log):
            self.check(True)
        self.assertIn("builder@1: build", log.getvalue())
        self.assertIn("android@1: outside", log.getvalue())
        self.assertEqual(self.tree.call_count, 6)
        self.assertEqual({call.args[1] for call in self.tree.call_args_list}, {
            "x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu", "aarch64-apple-darwin"})
        self.check()
        data = notices.render(self.root)
        self.assertIn(b"demo 1.0.0", data)
        record = next((self.base / "cargo-targets").glob("*.json"))
        self.assertNotIn(str(self.root), record.read_text())
        self.assertNotIn('"app"', record.read_text())
        targets = json.loads(record.read_text())["targets"]
        self.assertEqual(targets["aarch64-apple-darwin"], ["demo@1.0.0"])
        self.assertEqual(targets["x86_64-unknown-linux-gnu"], [])
        self.assertNotIn(b"builder", data)
        self.assertNotIn(b"android", data)
        self.tree.side_effect = None
        self.tree.return_value = {"builder@1"}
        with self.assertRaisesRegex(ValueError, "builder"):
            self.check(True)

    def test_missing_text_on_a_single_target_stops_the_update(self):
        self.crate(files={})
        self.tree.side_effect = lambda lock, target, edges: (
            {"demo@1.0.0"} if target == "aarch64-unknown-linux-gnu" else set())
        with self.assertRaisesRegex(ValueError, "demo.*missing license text"):
            self.check(True)

    def test_target_failure_and_unrecognized_output_stop_the_update(self):
        self.crate()
        self.tree.side_effect = subprocess.CalledProcessError(101, "cargo")
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            self.check(True)
        self.tree.side_effect = None
        self.tree.return_value = {"outside@1.0.0"}
        with self.assertRaisesRegex(ValueError, "outside"):
            self.check(True)

    def test_manifest_and_target_results_are_verified(self):
        self.crate()
        self.check(True)
        self.tree.return_value = set()
        with self.assertRaisesRegex(ValueError, "target"):
            self.check()
        record = next((self.base / "cargo-targets").glob("*.json"))
        snapshot = json.loads(record.read_text())
        del snapshot["targets"]["aarch64-apple-darwin"]
        record.write_text(json.dumps(snapshot))
        with self.assertRaisesRegex(ValueError, "incomplete release target"):
            notices.render(self.root)
        (self.lock.parent / "Cargo.toml").write_text("[dependencies]\n")
        with self.assertRaisesRegex(ValueError, "target"):
            notices.render(self.root)

    def test_runtime_is_pinned_shared_and_compared_with_the_toolchain(self):
        self.crate()
        self.check(True)
        second = self.root / "other"
        second.mkdir()
        (second / "Cargo.lock").write_bytes(self.lock.read_bytes())
        (second / "Cargo.toml").write_text("[package]\nname='other'\n")
        self.cargo.sync(self.root, second / "Cargo.lock", self.cache, True)
        data = notices.render(self.root)
        self.assertIn(b"Rust standard library 1.2.3", data)
        self.assertEqual(data.count(self.runtime.strip()), 1)
        self.library.return_value = ("1.2.3", b"changed")
        with self.assertRaisesRegex(ValueError, "library"):
            self.check()
        (self.base / "cargo" / (self.cargo.digest(self.runtime) + ".txt")).write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "library"):
            notices.render(self.root)

    def test_reviewed_compound_licenses_keep_mandatory_grants(self):
        policy = json.loads((self.base / "cargo-licenses.json").read_text())
        self.assertEqual(self.cargo.select(policy, "ISC AND (Apache-2.0 OR ISC)"), "ISC")
        self.assertEqual(self.cargo.select(policy, "Apache-2.0/MIT"), "MIT")
        expression = ("ISC AND (Apache-2.0 OR ISC) AND Apache-2.0 AND MIT AND BSD-3-Clause "
                      "AND (Apache-2.0 OR ISC OR MIT) AND (Apache-2.0 OR ISC OR MIT-0)")
        self.assertEqual(self.cargo.select(policy, expression), "ISC AND Apache-2.0 AND MIT AND BSD-3-Clause")
        self.assertEqual(self.cargo.select(policy, "Apache-2.0 OR ISC OR MIT"), "MIT")
        with self.assertRaisesRegex(ValueError, "choice"):
            self.cargo.select(policy, "Apache-2.0 OR ISC OR MIT-0")


class CargoTree(unittest.TestCase):
    def test_runtime_comes_from_the_selected_toolchain(self):
        import cargo_notices as cargo
        with tempfile.TemporaryDirectory() as work, mock.patch("subprocess.check_output") as run:
            lock = Path(work) / "Cargo.lock"
            path = lock.parent / "share/doc/rust/COPYRIGHT-library.html"
            path.parent.mkdir(parents=True)
            text = "Copyright notices for The Rust Standard Library\nfull text"
            path.write_text(text + "   \n")
            run.side_effect = ["rustc 1.2.3 (build)", work] * 2
            self.assertEqual(cargo.rust_library(lock), ("1.2.3", (text + "\n").encode()))
            path.write_text("")
            with self.assertRaisesRegex(ValueError, "library"):
                cargo.rust_library(lock)

    def test_local_package_cannot_hide_a_registry_pin(self):
        import cargo_notices as cargo
        with tempfile.TemporaryDirectory() as work, mock.patch("subprocess.check_output") as run:
            lock = Path(work) / "Cargo.lock"
            local = '[[package]]\nname="app"\nversion="1"\n'
            lock.write_text(local + local + f'source="{cargo.REGISTRY}"\n')
            run.return_value = "app v1 (/local/app)\napp v1\n"
            with self.assertRaisesRegex(ValueError, "ambiguous"):
                cargo.tree(lock, "aarch64-apple-darwin", "normal,no-proc-macro")

    def test_cargo_output_and_arguments(self):
        import cargo_notices as cargo
        with tempfile.TemporaryDirectory() as work:
            lock = Path(work) / "Cargo.lock"
            lock.write_text('[[package]]\nname="app"\nversion="1"\n')
            with mock.patch("subprocess.check_output") as run:
                run.return_value = "app v1 (/local/app)\ndemo v1.0\nhelper v1 (proc-macro)\ndemo v1.0 (*)\n"
                self.assertEqual(cargo.tree(lock, "aarch64-apple-darwin", "normal,build"),
                                 {"demo@1.0", "helper@1"})
                args = run.call_args.args[0]
                self.assertIn("--locked", args)
                self.assertIn("--offline", args)
                self.assertIn("aarch64-apple-darwin", args)
                self.assertIn("normal,build", args)
                for bad in ["", "demo v1.0\n", "app v1 (/local/app)\nunreadable\n"]:
                    run.return_value = bad
                    with self.assertRaises(ValueError):
                        cargo.tree(lock, "aarch64-apple-darwin", "normal,build")
