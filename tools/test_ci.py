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

    def test_shared_hook_fixtures_run_the_producer_and_consumer(self):
        for version in ("v0", "v1"):
            path = f"Tests/contract/deshi-hooks/{version}/07-stop.json"
            self.assertEqual(self.jobs(path), {"ci", "linux", "deshi-linux", "contracts"})
            self.assertEqual(self.jobs(path, present=()), {"ci", "linux"})

    def test_deshi_decision_fixtures_run_both_sides(self):
        path = "Tests/contract/deshi-decide/offer-bash.json"
        self.assertEqual(self.jobs(path), {"ci", "linux", "deshi-linux", "contracts"})
        self.assertEqual(self.jobs(path, present=()), {"ci", "linux"})

    def test_deshi_turn_reports_also_run_the_controller(self):
        for step in ("sent", "ended"):
            path = f"Tests/contract/deshi-hooks/v1/runner-turn-{step}.json"
            self.assertEqual(self.jobs(path, present=("deshi", "bocka", "dojo-runner")),
                             {"ci", "linux", "deshi-linux", "runner-linux", "contracts"})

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
            self.assertTrue(all(v == "true" for v in select([path], {"deshi", "bocka", "dojo-runner"}, True, False).values()))
            self.assertEqual(self.jobs(path), {"ci", "linux", "bocka-linux", "deshi-linux", "deb", "contracts"}, path)
        self.assertEqual(self.jobs("Makefile", present=()), {"ci", "linux", "deb"})
        self.assertEqual(self.jobs("deshi/src/main.rs", present=()), {"ci", "linux", "deb"})
        self.assertEqual(select(["README.md"], {"deshi"}, False, True),
                         {"ci": "false", "linux": "true", "deb": "true", "bocka-linux": "false", "deshi-linux": "true", "contracts": "false",
                          "runner-linux": "false"})

    def test_runner_control_is_its_own_component(self):
        all_three = ("bocka", "deshi", "dojo-runner")
        for path in ("dojo-runner/src/client.rs", "dojo-runner/tests/process.rs", "dojo-runner/README.md"):
            self.assertEqual(self.jobs(path, present=all_three), {"ci", "runner-linux"}, path)
            self.assertEqual(self.jobs(path, present=all_three, public=False), {"runner-linux"}, path)
        # Its lock and manifest are in the notices of the package.
        for path in ("dojo-runner/Cargo.lock", "dojo-runner/Cargo.toml"):
            self.assertEqual(self.jobs(path, present=all_three), {"ci", "runner-linux", "deb"}, path)
        # The Swift app and core tests decode the controller's contract fixtures.
        fixture = "dojo-runner/tests/contract/telemetry.json"
        self.assertEqual(self.jobs(fixture, present=all_three), {"ci", "linux", "runner-linux", "contracts"})
        self.assertEqual(self.jobs(fixture, present=all_three, public=False), {"linux", "runner-linux", "contracts"})
        # Unrelated sources still run independently.
        self.assertEqual(self.jobs("deshi/a.rs", present=all_three), {"deshi-linux", "contracts"})
        self.assertEqual(self.jobs("Sources/a.swift", present=all_three), {"ci", "linux", "contracts"})
        self.assertEqual(self.jobs("dojo-runner/src/a.rs", "bocka/a", present=all_three),
                         {"ci", "runner-linux", "bocka-linux", "contracts"})
        # A tree without it: a path there is a move out of a component, and everything runs.
        self.assertEqual(self.jobs("dojo-runner/src/client.rs"), {"ci", "linux", "bocka-linux", "deshi-linux", "deb", "contracts"})
        # Everything that runs everything runs it.
        for path in ("Makefile", ".github/workflows/ci.yml", "unknown"):
            self.assertIn("runner-linux", self.jobs(path, present=all_three), path)
        self.assertEqual(select(["README.md"], {"dojo-runner"}, False, True)["runner-linux"], "true")

    def test_runner_control_notices_are_compared_with_the_registry(self):
        for path in ("packaging/notices/cargo.json", "packaging/notices/cargo-targets/1.json", "tools/cargo_notices.py"):
            self.assertEqual(self.jobs(path, present=("dojo-runner",)), {"ci", "linux", "deb", "runner-linux"}, path)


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

    def test_runner_control_must_pass_when_it_is_selected(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml").read_text()
        mac = workflow.split("\n  ci:\n", 1)[1].split("\n  linux:\n", 1)[0]
        self.assertIn("working-directory: dojo-runner", mac)
        self.assertIn("cargo test --locked", mac)
        self.assertIn("make runner-oldest-rust", mac)
        job = workflow.split("\n  runner-linux:\n", 1)[1].split("\n  gate:\n", 1)[0].split("\n\n  ", 1)[0]
        self.assertIn("if: needs.changes.outputs.runner-linux == 'true'", job)
        for step in ("cargo fmt --check", "cargo clippy --locked --all-targets -- -D warnings", "cargo test --locked",
                     "make -C .. runner-oldest-rust", "notices.py --check-crates"):
            self.assertIn(step, job)
        # Nothing in the job starts a Runner, loads a model or installs a release: those tests stay ignored.
        for word in ("DOJO_TEST_RUNNER", "DOJO_TEST_MODEL", "--include-ignored"):
            self.assertNotIn(word, job)
        flags = select(["dojo-runner/src/server.rs"], {"bocka", "deshi", "dojo-runner"}, False, False)
        self.assertEqual(flags["runner-linux"], "true")
        needs = {job: {"result": "success" if value == "true" else "skipped"} for job, value in flags.items() if job != "ci"}
        needs.update(changes={"result": "success", "outputs": flags}, hygiene={"result": "success"})
        self.assertEqual(gate(needs), [])
        for result in ("cancelled", "failure", "skipped", ""):
            self.assertTrue(gate({**needs, "runner-linux": {"result": result}}), result)
        self.assertTrue(gate({k: v for k, v in needs.items() if k != "runner-linux"}))
        # Not selected, it has to have been skipped: a run nobody selected is no pass either.
        flags = select(["deshi/a.rs"], {"bocka", "deshi", "dojo-runner"}, False, False)
        needs = {job: {"result": "success" if value == "true" else "skipped"} for job, value in flags.items() if job != "ci"}
        needs.update(changes={"result": "success", "outputs": flags}, hygiene={"result": "success"})
        self.assertEqual(gate(needs), [])
        self.assertTrue(gate({**needs, "runner-linux": {"result": "success"}}))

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
