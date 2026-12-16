#!/usr/bin/env python3
"""tools/check-evidence against stand-ins for bocka and gh: never the real plan, never GitHub.

usage: python3 Tests/tools/check_evidence_test.py
"""
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOL = os.path.join(ROOT, "tools", "check-evidence")

O = "acme"
MAIN_SHA = "a" * 40
EXPERIMENT_SHA = "b" * 40
ELSEWHERE_SHA = "c" * 40

# gh answers by its exact arguments: (exit code, stdout).
GH = {
    f"pr view 10 -R {O}/runner --json state,mergedAt,mergeCommit":
        (0, json.dumps({"state": "MERGED", "mergedAt": "2026-11-10T09:00:00Z", "mergeCommit": {"oid": MAIN_SHA}})),
    f"pr view 11 -R {O}/runner --json state,mergedAt,mergeCommit": (0, json.dumps({"state": "OPEN"})),
    f"pr view 12 -R {O}/runner --json state,mergedAt,mergeCommit": (0, json.dumps({"state": "CLOSED"})),
    f"pr view 5 -R {O}/dojo --json state,mergedAt,mergeCommit":
        (0, json.dumps({"state": "MERGED", "mergedAt": "2026-11-09T09:00:00Z", "mergeCommit": {"oid": MAIN_SHA}})),
    f"pr view 7 -R {O}/bocka --json state,mergedAt,mergeCommit":
        (0, json.dumps({"state": "MERGED", "mergedAt": "2026-11-08T09:00:00Z", "mergeCommit": {"oid": MAIN_SHA}})),
    f"api repos/{O}/runner/commits/aaaaaaaa --jq .sha": (0, MAIN_SHA),
    f"api repos/{O}/runner/commits/bbbbbbbb --jq .sha": (0, EXPERIMENT_SHA),
    f"api repos/{O}/shade/commits/cccccccc --jq .sha": (0, ELSEWHERE_SHA),
    f"api repos/{O}/runner --jq .default_branch": (0, "main"),
    f"api repos/{O}/runner/compare/main...{MAIN_SHA} --jq .status": (0, "behind"),
    f"api repos/{O}/runner/compare/main...{EXPERIMENT_SHA} --jq .status": (0, "diverged"),
    f"api repos/{O}/shade --jq .default_branch": (0, "main"),
    f"api repos/{O}/shade/compare/main...{ELSEWHERE_SHA} --jq .status": (0, "identical"),
}

REPOS = textwrap.dedent(f"""\
    # test map
    owner = {O}
    R = runner
    H = shade
    B = bocka
    """)


def load_tool():
    """tools/check-evidence as a module, to call its functions. It has no .py, so by its path."""
    import importlib.machinery
    import importlib.util
    loader = importlib.machinery.SourceFileLoader("check_evidence", TOOL)
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader("check_evidence", loader))
    was, sys.dont_write_bytecode = sys.dont_write_bytecode, True
    try:
        loader.exec_module(module)
    finally:
        sys.dont_write_bytecode = was
    return module


def item(id, evidence, project="R", repos=()):
    return {"id": id, "project": project, "status": "done", "evidence": list(evidence), "repos": list(repos)}


class CheckEvidence(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = self.dir.name
        self.bin = os.path.join(d, "bin")
        os.mkdir(self.bin)
        self.plan = os.path.join(d, "plan.json")
        self.repos = os.path.join(d, "repos")
        with open(self.repos, "w") as f:
            f.write(REPOS)
        with open(os.path.join(d, "gh.json"), "w") as f:
            json.dump(GH, f)
        self.calls = os.path.join(d, "gh-calls")
        self.stub("gh", f"""
            import json, sys
            table = json.load(open({os.path.join(d, 'gh.json')!r}))
            key = " ".join(sys.argv[1:])
            open({self.calls!r}, "a").write(key + "\\n")
            code, out = table.get(key, (1, ""))
            if code: sys.stderr.write("HTTP 404: Not Found\\n")
            else: print(out)
            sys.exit(code)
            """)
        self.stub("bocka", f"""
            import sys, os
            if os.environ.get("BOCKA_STUB_FAIL"):
                sys.stderr.write("no plan configured\\n"); sys.exit(1)
            print(open({self.plan!r}).read())
            open({os.path.join(d, 'bocka-args')!r}, "w").write(" ".join(sys.argv[1:]))
            """)

    def tearDown(self):
        self.dir.cleanup()

    def stub(self, name, body):
        path = os.path.join(self.bin, name)
        with open(path, "w") as f:
            f.write(f"#!{sys.executable}\n" + textwrap.dedent(body))
        os.chmod(path, 0o755)

    def check(self, items, *args, env=None, repos=True):
        """repos=False leaves --repos out, so the map comes from the config folder (BOCKA_CONFIG_DIR here)."""
        with open(self.plan, "w") as f:
            json.dump({"command": "list", "schema_version": 1, "items": items}, f)
        e = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"],
                 BOCKA_CONFIG_DIR=os.path.join(self.dir.name, "config"), **(env or {}))
        named = ["--repos", self.repos] if repos else []
        p = subprocess.run([sys.executable, TOOL, *named, *args], capture_output=True, text=True, env=e)
        return p.returncode, p.stdout, p.stderr

    def rows(self, items, *args):
        code, out, err = self.check(items, "--json", *args)
        data = json.loads(out)
        return code, {(r["item"], r["evidence"]): (r["verdict"], r["detail"]) for r in data["results"]}, data

    def test_a_merged_pr_holds_and_an_open_or_closed_one_fails(self):
        code, rows, data = self.rows([item("R1", ["pr:10"]), item("R2", ["pr:11"]), item("R3", ["pr:12"])])
        self.assertEqual(rows[("R1", "pr:10")][0], "ok")
        self.assertIn("merged 2026-11-10 as aaaaaaaa in acme/runner", rows[("R1", "pr:10")][1])
        self.assertEqual(rows[("R2", "pr:11")], ("fail", "still open in acme/runner, not merged"))
        self.assertEqual(rows[("R3", "pr:12")], ("fail", "closed without a merge in acme/runner"))
        self.assertEqual(code, 1)
        self.assertEqual((data["checked"], data["failed"]), (3, 2))

    def test_a_pr_gh_cannot_find_fails_with_gh_reason(self):
        code, rows, _ = self.rows([item("R1", ["pr:99"])])
        self.assertEqual(rows[("R1", "pr:99")], ("fail", "not found in acme/runner: HTTP 404: Not Found"))
        self.assertEqual(code, 1)

    def test_a_commit_on_main_holds_and_one_off_main_warns_without_failing(self):
        code, rows, data = self.rows([item("R1", ["commit:aaaaaaaa"]), item("R2", ["commit:bbbbbbbb"])])
        self.assertEqual(rows[("R1", "commit:aaaaaaaa")], ("ok", "aaaaaaaa is on main in acme/runner"))
        verdict, detail = rows[("R2", "commit:bbbbbbbb")]
        self.assertEqual(verdict, "warn")
        self.assertIn("not on main (diverged)", detail)
        self.assertEqual(code, 0)
        self.assertEqual(data["warned"], 1)

    def test_a_commit_in_another_mapped_repo_fails_and_names_it(self):
        code, rows, _ = self.rows([item("R1", ["commit:cccccccc"])])
        self.assertEqual(rows[("R1", "commit:cccccccc")],
                         ("fail", "not in acme/runner; it is in acme/shade: write commit:shade@cccccccc"))
        self.assertEqual(code, 1)

    def test_a_commit_in_no_repo_fails(self):
        code, rows, _ = self.rows([item("R1", ["commit:dddddddd"])])
        self.assertEqual(rows[("R1", "commit:dddddddd")], ("fail", "no such commit in acme/runner"))

    def test_the_repo_comes_from_the_word_then_the_item_then_the_project(self):
        code, rows, _ = self.rows([
            item("R1", ["pr:dojo#5"]),                      # the word names it (no owner: the map's)
            item("R2", ["pr:7"], repos=["bocka"]),          # the item's single repos entry
            item("H1", ["commit:shade@cccccccc"], project="H"),
        ])
        self.assertEqual(rows[("R1", "pr:dojo#5")][0], "ok")
        self.assertEqual(rows[("R2", "pr:7")][0], "ok")
        self.assertEqual(rows[("H1", "commit:shade@cccccccc")], ("ok", "cccccccc is on main in acme/shade"))
        self.assertEqual(code, 0)

    def test_proof_that_is_not_on_github_is_skipped(self):
        code, rows, data = self.rows([item("R1", ["test:make check", "file:docs/x.md"]), item("R2", ["none"])])
        self.assertEqual(rows[("R1", "test:make check")], ("skipped", "not on GitHub"))
        self.assertEqual(rows[("R1", "file:docs/x.md")], ("skipped", "not on GitHub"))
        self.assertEqual(rows[("R2", "none")], ("skipped", "no proof recorded"))
        self.assertEqual((code, data["checked"]), (0, 0))
        self.assertFalse(os.path.exists(self.calls), "gh was called for proof it cannot check")

    def test_an_item_with_no_repository_fails(self):
        code, rows, _ = self.rows([item("Z1", ["pr:1"], project="Z"), item("Z2", ["pr:1"], project="Z", repos=["a", "b"])])
        self.assertEqual(rows[("Z1", "pr:1")][0], "fail")
        self.assertIn("no repository", rows[("Z1", "pr:1")][1])
        self.assertEqual(rows[("Z2", "pr:1")][0], "fail")

    def test_item_and_project_select(self):
        code, rows, _ = self.rows([item("R1", ["pr:10"]), item("R2", ["pr:11"])], "--item", "R1")
        self.assertEqual(list(rows), [("R1", "pr:10")])
        self.assertEqual(code, 0)
        self.check([item("R1", ["pr:10"])], "--project", "R")
        self.assertEqual(open(os.path.join(self.dir.name, "bocka-args")).read(), "list --json --project R")

    def test_an_unknown_item_or_a_failing_bocka_stops_with_2(self):
        code, _, err = self.check([item("R1", ["pr:10"])], "--item", "R9")
        self.assertEqual(code, 2)
        self.assertIn("no such item: R9", err)
        code, _, err = self.check([], env={"BOCKA_STUB_FAIL": "1"})
        self.assertEqual(code, 2)
        self.assertIn("no plan configured", err)

    def test_the_map_comes_from_the_config_folder_when_none_is_named(self):
        config = os.path.join(self.dir.name, "config")
        os.mkdir(config)
        with open(os.path.join(config, "evidence-repos"), "w") as f:
            f.write(REPOS)
        code, out, err = self.check([item("R1", ["pr:10"])], repos=False)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("merged 2026-11-10 as aaaaaaaa in acme/runner", out)

    def test_no_map_in_the_config_folder_stops_with_2_and_says_how_to_make_one(self):
        code, out, err = self.check([item("R1", ["pr:10"])], repos=False)
        self.assertEqual((code, out), (2, ""))
        self.assertIn(os.path.join(self.dir.name, "config", "evidence-repos"), err)
        self.assertIn(os.path.join("tools", "evidence-repos.example"), err)
        self.assertFalse(os.path.exists(self.calls), "gh was called with no map")

    def test_the_committed_map_is_an_example_and_nothing_else_is_committed(self):
        owner, projects = load_tool().load_repo_map(os.path.join(ROOT, "tools", "evidence-repos.example"))
        self.assertEqual(owner, "your-account")
        self.assertTrue(projects)
        self.assertFalse(os.path.exists(os.path.join(ROOT, "tools", "evidence-repos")),
                         "a real map belongs in the config folder, not in the repository")

    def test_the_text_report_ends_with_the_counts(self):
        code, out, _ = self.check([item("R1", ["pr:10", "commit:bbbbbbbb", "none"])])
        lines = out.strip().splitlines()
        self.assertTrue(lines[0].startswith("ok      R1"), lines)
        self.assertEqual(lines[-1], "2 checked, 0 failed, 1 warned, 1 skipped")


if __name__ == "__main__":
    unittest.main(verbosity=1)
