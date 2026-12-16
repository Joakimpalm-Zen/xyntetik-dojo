from pathlib import Path
import unittest

from ci import gate, select


class Changes(unittest.TestCase):
    def jobs(self, *paths, public=True, present=("bocka", "deshi")):
        return {key for key, value in select(paths, set(present), public, False).items() if value == "true"}

    def test_components_and_docs(self):
        self.assertEqual(self.jobs("README.md", "docs/manual", "other/guide.md"), set())
        self.assertEqual(self.jobs("Sources/a.swift", "Tests/a", "tools/readme.md"), {"ci", "linux", "contracts"})
        self.assertEqual(self.jobs("bocka/README.md"), {"ci", "bocka-linux", "contracts"})
        self.assertEqual(self.jobs("deshi/a.rs"), {"deshi-linux", "contracts"})
        self.assertEqual(self.jobs("bocka/test", "deshi/test", "Sources/x", public=False),
                         {"linux", "bocka-linux", "deshi-linux", "contracts"})
        self.assertEqual(self.jobs("Sources/a", "docs/a"), {"ci", "linux", "contracts"})

    def test_host_builds_when_embedded_plan_changes(self):
        for path in ("bocka/Package.swift", "bocka/Sources/BockaGTK/PlanPart.swift",
                     "bocka/Sources/BockaCore/PlanReader.swift"):
            self.assertIn("linux", self.jobs(path), path)

    def test_packaging(self):
        for path in ("packaging/linux/a", "Package.resolved", "Package.swift", "tools/dojo-mcp.py",
                     "THIRD-PARTY-NOTICES"):
            self.assertEqual(self.jobs(path), {"ci", "linux", "deb", "contracts"}, path)
        self.assertEqual(self.jobs("deshi/Cargo.lock"), {"deshi-linux", "deb", "contracts"})
        self.assertEqual(self.jobs("bocka/packaging/a"), {"ci", "bocka-linux", "deb", "contracts"})

    def test_cargo_notices_are_compared_with_the_registry_after_import(self):
        for path in ("packaging/notices/cargo.json", "packaging/notices/cargo-licenses.json",
                     "packaging/notices/cargo/123.txt", "tools/notices.py", "tools/cargo_notices.py"):
            self.assertEqual(self.jobs(path), {"ci", "linux", "deb", "deshi-linux", "contracts"}, path)
            self.assertEqual(self.jobs(path, present=()), {"ci", "linux", "deb"}, path)

    def test_full_runs_and_missing_components(self):
        for path in (".github/workflows/ci.yml", "Makefile", "unknown", ".github/actions/readme.md"):
            self.assertTrue(all(v == "true" for v in select([path], {"deshi", "bocka"}, True, False).values()))
        self.assertEqual(self.jobs("Makefile", present=()), {"ci", "linux", "deb"})
        self.assertEqual(self.jobs("deshi/src/main.rs", present=()), {"ci", "linux", "deb"})
        self.assertEqual(select(["README.md"], {"deshi"}, False, True),
                         {"ci": "false", "linux": "true", "deb": "true", "bocka-linux": "false", "deshi-linux": "true", "contracts": "false"})


class Gate(unittest.TestCase):
    def setUp(self):
        self.flags = select(["tools/x"], set(), True, False)
        self.needs = {name: {"result": "success" if value == "true" else "skipped"}
                      for name, value in self.flags.items() if name != "ci"}
        self.needs["changes"] = {"result": "success", "outputs": self.flags}
        self.needs["hygiene"] = {"result": "success"}

    def test_contracts_use_the_built_components_and_must_pass(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml").read_text()
        self.assertIn("make contracts BOCKA=", workflow)
        self.assertIn("python3 scripts/test.py --all-targets", workflow)
        for path in ("Sources/Core.swift", "bocka/Makefile", "deshi/Cargo.toml"):
            flags = select([path], {"bocka", "deshi"}, False, False)
            self.assertEqual(flags["contracts"], "true")
            needs = {job: {"result": "success" if value == "true" else "skipped"}
                     for job, value in flags.items() if job != "ci"}
            needs.update(changes={"result": "success", "outputs": flags}, hygiene={"result": "success"})
            self.assertEqual(gate(needs), [])
            for result in ("cancelled", "failure", "skipped"):
                self.assertTrue(gate({**needs, "contracts": {"result": result}}))

    def test_mac_runs_independently_for_swift(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml").read_text()
        gate_job = workflow.split("\n  gate:\n", 1)[1]
        needs = gate_job.split("    needs: [", 1)[1].split("]", 1)[0]
        self.assertEqual({job.strip() for job in needs.split(",")}, set(self.needs))
        flags = select(["Sources/App.swift"], set(), True, False)
        self.assertEqual(flags["ci"], "true")
        self.needs["changes"]["outputs"] = flags
        self.assertEqual(gate(self.needs), [])

    def test_docs_only_still_require_the_selector_and_hygiene(self):
        self.needs["changes"]["outputs"] = select(["README.md"], set(), True, False)
        self.needs["linux"]["result"] = "skipped"
        self.assertEqual(gate(self.needs), [])
        for name in ("changes", "hygiene"):
            self.assertTrue(gate({**self.needs, name: dict(self.needs[name], result="failure")}))

    def test_only_exact_match_passes(self):
        self.assertEqual(gate(self.needs), [])
        for name in self.needs:
            expected = self.needs[name]["result"]
            for result in ("cancelled", "failure", "skipped", "success", ""):
                if result != expected:
                    wrong = dict(self.needs[name], result=result)
                    self.assertTrue(gate({**self.needs, name: wrong}), (name, result))
            self.assertTrue(gate({k: v for k, v in self.needs.items() if k != name}), name)

    def test_missing_or_invalid_outputs_never_authorize_a_skip(self):
        for name in ("deb", "ci"):
            with self.subTest(name=name):
                original = self.flags[name]
                self.flags[name] = ""
                self.assertTrue(gate(self.needs))
                del self.flags[name]
                self.assertTrue(gate(self.needs))
                self.flags[name] = original
