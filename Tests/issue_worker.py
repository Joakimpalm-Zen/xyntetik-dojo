"""Use the actual worker and plan command, with the model replaced by scripted tool calls."""
import os
from pathlib import Path
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "deshi/tests"))
import worker


class IssueWorker(unittest.TestCase):
    def test_worker_shell_uses_the_linked_plan(self):
        session = worker.Worker()
        self.addCleanup(session.doCleanups)
        session.setUp()
        root = session.root
        cli = Path(os.environ["DOJO_CONTRACT_BOCKA"]).resolve(strict=True)
        (root / "bin").mkdir()
        (root / "bin/bocka").symlink_to(cli)
        plan = str(root / "linked plan")
        session.env.update(BOCKA_STORE=plan, BOCKA_ITEM="T1", BOCKA_ACTOR="worker",
                           BOCKA_CACHE_DIR=str(root / "cache"),
                           BOCKA_LOCK_DIR=str(root / "locks"), BOCKA_CONFIG_DIR=str(root / "config"),
                           PATH=str(root / "bin") + os.pathsep + session.env["PATH"])

        def bocka(*args):
            return subprocess.check_output([cli, *args], env=session.env, text=True, cwd=root)

        bocka("init", plan, "--name", "Linked")
        bocka("project", "new", "T", "Example")
        bocka("new", "--parent", "T", "--title", "One")
        session.play(worker.reply(calls=[worker.call("bash", command='bocka show "$BOCKA_ITEM"')]),
                     worker.reply(calls=[worker.call("bash", command='bocka claim "$BOCKA_ITEM"')]),
                     worker.reply(calls=[worker.call("bash", command='bocka set "$BOCKA_ITEM" title=Updated')]),
                     worker.reply("Done"))
        result = session.prompt("Check the linked item")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("title: One", session.requests[1]["messages"][-1]["content"])
        self.assertIn("claimed by worker", session.requests[2]["messages"][-1]["content"])
        changed = bocka("show", "T1")
        self.assertIn("title: Updated", changed)
        self.assertIn("claimed_by: worker", changed)


if __name__ == "__main__":
    unittest.main()
