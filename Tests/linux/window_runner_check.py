#!/usr/bin/env python3
"""Check passive status and explicit actions on the Runner tab in the Ubuntu window.

Runs the real window in a private X server in its driven mode (DOJO_SMOKE=1 DOJO_SMOKE_DRIVEN=1: a
state folder of its own, one shell pane that waits for a line, no routine), sends real clicks through
the server's test extension, and reads what came of them from the window's state file
(DOJO_TEST_STATE). No picture is compared.

The window asks the program named dojo-runner beside its own program. Here that is never the real
control program: it is a stand-in this script writes, beside a copy of the window's program in a
folder of the script's own. The stand-in writes down every call, answers from a file, and can be made
silent. No supervisor, no Runner and no model is started by anything here.

  Where the window's program has no dojo-runner beside it, the window has no Runner tab.
  With one: the tab is there, between the plan's place and All, and nothing was asked yet.
  A click on the tab: one call, `status --if-running --json`, and the tab says no supervisor runs.
  Refresh, with a status to answer: a second call, and the rows of that status. An address with a
  name and a password in it is shown without them.
  Refresh, with a stand-in that says nothing: the tab says so after the window's own three seconds,
  the stand-in and what it started are gone, and the window goes on.
  A click on All: the panes show, and a second later nothing more was asked.
  The stand-in is replaced by a link to itself while the window is up: the tab and Refresh say that it
  is not run, and it is not.
  Where dojo-runner is a link to a program, the tab says that it is not used, and nothing was called.
  Start Primary with nothing set up says how to set Primary up; with Primary set it asks the controller to start it.

    window_runner_check.py <xyntetik-dojo> [--required]

Never on the screen of whoever runs it: the X server is one this script starts and ends itself
(Xvfb, found on the PATH or named with XVFB=). Without one it says SKIPPED and ends with status 0,
or 1 with --required. The keys and the pointer are the plan's own check's, in bocka/Tests/gtk.
"""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "bocka", "Tests", "gtk"))
from window_size import resize  # noqa: E402
from window_click_check import Hands, end, state  # noqa: E402

NAME = "window runner check"
CONTRACT = os.path.join(HERE, "..", "..", "dojo-runner", "tests", "contract")
ASKED = "status --if-running --json"
MACHINE = "machine --json"
NOTHING = "This status check started and changed nothing."
# Every call is a line in the file beside it. It answers from another, or says nothing for as long as a
# third is there, with a program of its own running meanwhile.
STAND_IN = """#!/bin/sh
printf '%s\\n' "$*" >> "$0.calls"
if [ -e "$0.silent" ]; then
    sleep 300 &
    echo "$$ $!" > "$0.pids"
    wait
fi
cat "$0.answer"
"""
RUNNING = []


def skipped(why, required):
    print("%s: SKIPPED, %s" % (NAME, why))
    sys.exit(1 if required else 0)


def failed(why):
    print("%s: FAILED, %s" % (NAME, why))
    sys.exit(1)


def wait_for(path, what, said, seconds=15):
    until = time.time() + seconds
    now = None
    while time.time() < until:
        now = state(path)
        try:
            if now is not None and what(now):
                return now
        except (KeyError, TypeError):
            pass
        if RUNNING and RUNNING[0].poll() is not None:
            failed("the window ended by itself, with status %d, while the check waited: %s; its last state: %s"
                   % (RUNNING[0].returncode, said, now))
        time.sleep(0.05)
    failed("%s within %d s; the state: %s" % (said, seconds, now))


def start(dojo, env, display, ours, port):
    shown = subprocess.Popen([dojo], stdout=subprocess.DEVNULL,
                             env=dict(env, DISPLAY=display, GDK_BACKEND="x11", GSK_RENDERER="cairo", G_DEBUG="fatal-criticals",
                                      DBUS_SESSION_BUS_ADDRESS="disabled:", GTK_A11Y="none", GIO_USE_VFS="local",
                                      GTK_IM_MODULE="gtk-im-context-simple", DOJO_SMOKE="1", DOJO_SMOKE_DRIVEN="1",
                                      DOJO_PORT=port, DOJO_TEST_STATE=ours))
    RUNNING[:] = [shown]
    return shown


def up(ours):
    return wait_for(ours, lambda s: s["panes"] == 1 and s["live"] == 1 and s["shown"] == "panes" and "pane" in s["where"],
                    "the window did not come up with its one running pane shown")


# The hands, once there are some: `place` scrolls with them to what is out of the window's sight.
HANDS = []
# Leave a margin for controls inside the scrolling view of the 1500 by 950 window.
SIGHT = 930


def wheel(hands, at, down):
    """Three notches of the wheel at `at`, as a person scrolls."""
    hands.xtst.XTestFakeMotionEvent(hands.display, -1, int(at[0]), int(at[1]), 0)
    for _ in range(3):
        hands.xtst.XTestFakeButtonEvent(hands.display, 5 if down else 4, 1, 0)
        hands.xtst.XTestFakeButtonEvent(hands.display, 5 if down else 4, 0, 0)
    hands.x11.XFlush(hands.display)


def place(path, name, said):
    """Where a thing of the window is, once it is there, scrolled into sight first when it is not."""
    # The status strip sits below the scrolling view. Its centre can land at
    # or below SIGHT depending on the theme. Scrolling cannot move it.
    if name in ("runnerStatus", "runnerStatusAction"):
        def visible(s):
            x, y = s["where"][name]
            return 0 < x < 1500 and 0 < y < 950
        return wait_for(path, visible, said)["where"][name]
    where = wait_for(path, lambda s: name in s["where"], said)["where"][name]
    for _ in range(60):
        if name.startswith("runnerCard:") or name == "runnerDownload":
            # GTK can move the card or the Hub download button as it lays out new rows.
            # Check the target against a second sample of the driven window.
            time.sleep(0.15)
            latest = wait_for(path, lambda s: name in s["where"], said)["where"][name]
            if latest != where:
                where = latest
                continue
        if not HANDS or 10 < where[1] < SIGHT:
            return where
        # Use the gutter between columns, clear of the nested telemetry and catalogue scrollers.
        wheel(HANDS[0], (792, 520), where[1] >= SIGHT)
        time.sleep(0.4)
        where = wait_for(path, lambda s: name in s["where"], said)["where"][name]
    failed("%s stays out of sight at %s" % (name, where))


def calls(helper):
    try:
        with open(helper + ".calls") as f:
            return f.read().splitlines()
    except FileNotFoundError:
        return []


def runs(pid):
    """Whether it runs: not gone, and not ended with nobody having collected it yet."""
    try:
        with open("/proc/%d/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except (FileNotFoundError, ProcessLookupError):
        return False


def settled(ours, helper):
    """The look and the memory reading after it are done, so that nothing above the rows moves any more."""
    return wait_for(ours, lambda s: s["shown"] == "runner" and not s["runnerLooking"] and len(calls(helper)) >= 2
                    and s["runnerCard"]["readings"] not in ("", "Reading this computer's memory…"),
                    "the look and the memory reading after it did not finish")


def a_copy(dojo, folder, name):
    """The window's program in a folder of this script's own, where a stand-in can be put beside it."""
    home = os.path.join(folder, name)
    os.mkdir(home, 0o700)
    return shutil.copy2(dojo, os.path.join(home, "xyntetik-dojo")), os.path.join(home, "dojo-runner")


def answer(result):
    return json.dumps({"schema": "dojo.runner.v1", "id": None, "ok": True, "result": result}) + "\n"


def without_the_program(dojo, env, display, folder, port):
    ours = os.path.join(folder, "none.json")
    shown = start(dojo, env, display, ours, port)
    try:
        now = up(ours)
        if "runnerTab" in now["where"] or now["runnerRows"]:
            failed("the window has a Runner tab though no dojo-runner is beside its program: %s" % now)
        print("%s: no control program beside the window's program, and no Runner tab" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


def with_a_stand_in(dojo, env, display, folder, hands, port):
    copy, helper = a_copy(dojo, folder, "with")
    with open(helper, "w") as f:
        f.write(STAND_IN)
    os.chmod(helper, 0o755)
    shutil.copy(os.path.join(CONTRACT, "look-none.json"), helper + ".answer")
    ours = os.path.join(folder, "with.json")
    shown = start(copy, env, display, ours, port)
    try:
        up(ours)
        tab = place(ours, "runnerTab", "the window has no Runner tab though dojo-runner is beside its program")
        if tab[0] >= place(ours, "allTab", "the window has no All tab")[0]:
            failed("the Runner tab is not before All in the strip: %s" % state(ours)["where"])
        time.sleep(1)
        if calls(helper) or state(ours)["runnerRows"]:
            failed("the control program was asked before the tab was opened: %s" % calls(helper))

        hands.click(tab)
        none = wait_for(ours, lambda s: s["shown"] == "runner" and not s["runnerLooking"] and len(s["runnerRows"]) == 2,
                        "a click on the Runner tab did not show what a look found")
        wait_for(ours, lambda s: len(calls(helper)) >= 2 and s["runnerCard"]["readings"].startswith("Memory not available"),
                 "with no supervisor, the memory was not read once by the program")
        if none["runnerRows"] != ["No Runner supervisor runs, so nothing is managed here.", NOTHING] or calls(helper) != [ASKED, MACHINE]:
            failed("the first look: rows %s, calls %s" % (none["runnerRows"], calls(helper)))
        print("%s: the tab asked once, with %r, says that no supervisor runs, and read the memory with %r" % (NAME, ASKED, MACHINE))

        # A status, with an address that carries a name and a password.
        with open(os.path.join(CONTRACT, "status.json")) as f:
            status = json.load(f)
        status["endpoints"][0]["url"] = "http://owner:" + "hunter2secret" + "@127.0.0.1:8080/v1?api_key=querysecret"
        with open(helper + ".answer", "w") as f:
            f.write(answer(status))
        hands.click(place(ours, "runnerRefresh", "the Runner tab has no Refresh"))
        seen = wait_for(ours, lambda s: not s["runnerLooking"] and len(s["runnerRows"]) > 2, "Refresh did not show the status")
        rows = seen["runnerRows"]
        wanted = ["Runner supervisor 0.1.0, process 4100, running since 2026-12-15T22:04:09.000Z.",
                  "worker: serving, model model.gguf, profile inkling-q4, http://127.0.0.1:18200, Runner 1.25.1, started from a command line.",
                  "helper failed: error: small.gguf is not a GGUF file",
                  "by-hand: http://[redacted: credentials]@127.0.0.1:8080/v1?api_key=[redacted: secret], answers, runner 1.25.1.", NOTHING]
        missing = [row for row in wanted if row not in rows]
        if missing or calls(helper) != [ASKED, MACHINE, ASKED] or any(secret in "\n".join(rows) for secret in ("hunter2secret", "owner:", "querysecret")):
            failed("the status: rows %s, missing %s, calls %s" % (rows, missing, calls(helper)))
        print("%s: Refresh asked once more and shows the status, the address without its name and password" % NAME)

        # A program that says nothing: the window's own limit, and nothing left running.
        open(helper + ".silent", "w").close()
        began = time.time()
        hands.click(place(ours, "runnerRefresh", "the Runner tab has no Refresh"))
        wait_for(ours, lambda s: s["runnerLooking"], "Refresh did not ask", seconds=5)
        # A second press while it waits asks for no second look.
        hands.click(place(ours, "runnerRefresh", "the Runner tab has no Refresh"))
        silent = wait_for(ours, lambda s: not s["runnerLooking"], "the tab still waits for a program that says nothing", seconds=20)
        took = time.time() - began
        if silent["runnerRows"] != ["The Runner control program did not answer in 3 seconds, and was ended.", NOTHING] or took > 10:
            failed("a silent program: rows %s after %.1f s" % (silent["runnerRows"], took))
        if calls(helper) != [ASKED, MACHINE, ASKED, ASKED]:
            failed("a press while the look was under way asked again: %s" % calls(helper))
        with open(helper + ".pids") as f:
            pids = [int(word) for word in f.read().split()]
        until = time.time() + 10
        while any(runs(pid) for pid in pids) and time.time() < until:
            time.sleep(0.05)
        if len(pids) != 2 or any(runs(pid) for pid in pids):
            failed("the silent program or what it started still runs: %s" % pids)
        if shown.poll() is not None or silent["live"] != 1:
            failed("the window or its pane's session was gone after a silent control program: %s" % silent)
        print("%s: a program that says nothing was ended with what it started after %.1f s, and the window goes on" % (NAME, took))
        os.remove(helper + ".silent")

        # Away from the tab nothing asks.
        hands.click(place(ours, "allTab", "the window has no All tab"))
        wait_for(ours, lambda s: s["shown"] == "panes", "a click on All did not show the panes")
        time.sleep(1.5)
        if calls(helper) != [ASKED, MACHINE, ASKED, ASKED]:
            failed("the control program was asked while its tab did not show: %s" % calls(helper))
        print("%s: with the tab not showing, nothing asked" % NAME)

        # The program is looked at before every call. Replaced by a link while the window is up, here to the
        # very stand-in that was run before, it is not run again.
        elsewhere = os.path.join(os.path.dirname(helper), "elsewhere")
        os.rename(helper, elsewhere)
        os.symlink(elsewhere, helper)
        hands.click(place(ours, "runnerTab", "the window has no Runner tab"))
        swapped = wait_for(ours, lambda s: s["shown"] == "runner" and not s["runnerLooking"] and "is not run" in s["runnerRows"][0],
                           "a program that became a link while the window was up was not refused")
        hands.click(place(ours, "runnerRefresh", "the Runner tab has no Refresh"))
        time.sleep(1)
        if calls(helper) != [ASKED, MACHINE, ASKED, ASKED] or calls(elsewhere) or state(ours)["runnerRows"] != swapped["runnerRows"]:
            failed("a program that became a link was run: %s %s, rows %s" % (calls(helper), calls(elsewhere), state(ours)["runnerRows"]))
        print("%s: a program replaced by a link while the window was up is not run" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


class Controller:
    """One desktop connection. The status subscription can arrive between RPCs."""
    status = {"role", "instance", "endpoint", "operation", "telemetry", "turn"}

    def __init__(self, client, stream):
        self.client, self.stream = client, stream
        self.watch = None

    def send(self, msg, **fields):
        frame = dict(schema=msg["schema"], id=msg["id"], **fields)
        self.client.sendall((json.dumps(frame) + "\n").encode())

    def __call__(self, op, params, value):
        msg = json.loads(self.stream.readline())
        if msg["op"] == "watch":
            self.subscribe(self.status, msg)
            self.send(self.watch, ok=True, result=dict(instances=[]))
            msg = json.loads(self.stream.readline())
        if (msg["schema"], msg["op"], msg["params"]) != ("dojo.runner.v1", op, params):
            failed("expected %s, got %s" % (op, msg))
        self.send(msg, ok=True, result=value)

    def subscribe(self, topics, msg=None):
        if self.watch:
            if msg:
                failed("another watch started before ending the current one")
            self("stream.end", dict(stream=self.watch["id"]), {})
        self.watch = msg or json.loads(self.stream.readline())
        if self.watch["op"] != "watch" or set(self.watch["params"]["topics"]) != topics:
            failed("unexpected subscription %s" % self.watch)
        return self.watch


def starting(dojo, env, display, folder, hands, port):
    """Runner starts from the Runner tab: Start Primary through the local controller."""
    copy, helper = a_copy(dojo, folder, "starting")
    with open(helper, "w") as f:
        f.write(STAND_IN)
    os.chmod(helper, 0o755)
    shutil.copy(os.path.join(CONTRACT, "look-none.json"), helper + ".answer")
    ours = os.path.join(folder, "starting.json")
    shown = start(copy, env, display, ours, port)
    try:
        up(ours)
        hands.click(place(ours, "runnerTab", "Runner missing"))
        settled(ours, helper)
        hands.click(place(ours, "runnerAdvanced", "no advanced controls"))
        with socket.socket(socket.AF_UNIX) as server:
            path = os.path.join(folder, "start.sock")
            server.bind(path)
            server.settimeout(8)
            server.listen()
            with open(helper + ".answer", "w") as f:
                f.write(answer({"socket": path, "protocol": 1}))
            hands.click(place(ours, "runnerStartPrimary", "no Start Primary"))
            client, _ = server.accept()
            client.settimeout(8)
            with client, client.makefile("rb") as stream:
                reply = Controller(client, stream)

                def status(revision, primary, operations=()):
                    roles = dict(revision=revision, roles=dict(primary=primary, helper=None))
                    reply("status", {}, dict(roles=roles, instances=[], endpoints=[], operations=list(operations)))

                reply("desktop.hello", {}, {})
                # Nothing set up: the steps, and nothing started.
                status(0, None)
                reply("profile.list", {}, {"profiles": []})
                wait_for(ours, lambda s: any(row.startswith("No model is set up for Primary yet") for row in s["runnerGroups"]),
                         "Start Primary with no Primary did not say how to set one up")
                print("%s: Start Primary with nothing set up explained the first setup and started nothing" % NAME)
                # Set up: one explicit start, on the same connection.
                wait_for(ours, lambda s: not s["runnerLooking"] and "runnerStartPrimary" in s["where"], "Start Primary gone")
                hands.click(place(ours, "runnerStartPrimary", "Start Primary gone"))
                status(3, dict(profile_id="small"))
                reply("role.resolve", dict(role="primary", base_revision=3), dict(wait="load-1"))
                status(3, dict(profile_id="small"), [dict(kind="start", operation_id="load-1", phase="loading")])
                reply("profile.list", {}, {"profiles": [{"profile_id": "small", "revision": 1}]})
                wait_for(ours, lambda s: any("Operation load-1 requested" in row for row in s["runnerGroups"]),
                         "Start Primary did not start the role through the controller")
                print("%s: Start Primary started the role through the controller" % NAME)
    finally:
        end(shown)


def managing(dojo, env, display, folder, hands, port):
    """Drive the management buttons against a private supervisor socket."""
    copy, helper = a_copy(dojo, folder, "controls")
    with open(helper, "w") as f:
        f.write(STAND_IN)
    os.chmod(helper, 0o755)
    shutil.copy(os.path.join(CONTRACT, "look-none.json"), helper + ".answer")
    previous = os.path.join(folder, ".dojo", "runner")
    os.makedirs(previous)
    with open(os.path.join(previous, "model"), "x") as f:
        f.write("org/old:Q8_0\n")
    ours = os.path.join(folder, "manage.json")
    shown = start(copy, env, display, ours, port)
    try:
        up(ours)
        hands.click(place(ours, "runnerTab", "Runner missing"))
        settled(ours, helper)
        if state(ours)["runnerAdvancedOpen"]:
            failed("the advanced controls were open before anyone opened them")
        hands.click(place(ours, "runnerAdvanced", "no advanced controls"))
        manage = place(ours, "runnerManage", "Manage missing")
        if calls(helper) != [ASKED, MACHINE]:
            failed("the tab started something before Manage: %s" % calls(helper))
        with socket.socket(socket.AF_UNIX) as server:
            path = os.path.join(folder, "control.sock")
            server.bind(path)
            server.settimeout(8)
            server.listen()
            with open(helper + ".answer", "w") as f:
                f.write(answer({"socket": path, "protocol": 1}))
            hands.click(manage)
            client, _ = server.accept()
            client.settimeout(8)
            with client, client.makefile("rb") as stream:
                reply = Controller(client, stream)

                with open(os.path.join(CONTRACT, "turns.json")) as fixture:
                    turns = json.load(fixture)
                with open(os.path.join(CONTRACT, "events.json")) as fixture:
                    events = json.load(fixture)
                instance_id = turns["turns"][0]["instance_id"]

                def menu(revision, primary, override=None):
                    choices = dict(revision=revision, roles=dict(primary=primary, helper=None))
                    local = dict(instance_id=instance_id, name="example", state="serving", started_by="cli")
                    reply("status", {}, dict(roles=choices, instances=[local], endpoints=[], operations=[], local_override=override))
                    reply("profile.list", {}, {"profiles": [{"profile_id": "example", "revision": 1}]})

                reply("desktop.hello", {}, {})
                reply("profile.import", {}, dict(imported=False, previous_model="org/old:Q8_0", previous_context=32768))
                menu(5, None)
                wait_for(ours, lambda s: any("org/old:Q8_0" in row and "32768" in row for row in s["runnerGroups"]),
                         "the previous choice could not be recovered")
                hands.click(place(ours, "runnerChoice", "previous choice missing"))
                place(ours, "runnerHeaders", "review should open a form without contacting the Hub")
                hands.click(place(ours, "runnerManage", "update controls missing"))
                menu(5, None, dict(state="invalid", reason="Missing model file", saved_present=False))
                wait_for(ours, lambda s: "Missing model file" in s["runnerGroups"], "invalid override was not explained")
                hands.click(place(ours, "runnerChoice", "Turn off missing"))
                reply("override.off", {}, {})
                menu(5, None, dict(state="saved"))
                wait_for(ours, lambda s: any("local.saved" in row for row in s["runnerGroups"]), "override not parked")
                hands.click(place(ours, "runnerChoice", "Turn on missing"))
                reply("override.on", {}, {})
                menu(5, None, dict(state="active", file="/model.gguf", args=["-c", "16384"], env_names=["THREADS"]))
                wait_for(ours, lambda s: "Environment names · THREADS" in s["runnerGroups"], "active override missing")
                hands.click(place(ours, "runnerChoice", "Primary start missing"))
                reply("role.resolve", dict(role="primary", base_revision=5), dict(wait="load"))
                menu(5, None)
                print("%s: Primary showed a local override before any profile and both switches reached the controller" % NAME)
                print("%s: Previous model and context were offered once, without a download" % NAME)
                # The first button on the previous screen starts the override.
                # Wait for the unassigned role before reading its replacement.
                wait_for(ours, lambda s: not s["runnerLooking"] and
                                 "Primary · Choose a profile below" in s["runnerGroups"] and
                                 "runnerChoice" in s["where"], "profile choice missing")
                hands.click(place(ours, "runnerChoice", "profile choice missing"))
                reply("role.set", dict(role="primary", profile_id="example", base_revision=5), {})
                menu(6, dict(profile_id="example"))
                wait_for(ours, lambda s: "Primary · example" in s["runnerGroups"], "the role did not change")
                def send_strip(**fields):
                    reply.send(reply.watch, **fields)

                def expect_strip(**fields):
                    wait_for(ours, lambda s: all((s.get("runnerStatusLine") or {}).get(k) == v
                                                for k, v in fields.items()), "status row missing %s" % fields)

                def expect_badge(label):
                    wait_for(ours, lambda s: s.get("runnerBadge") == label,
                             "Runner tab did not show %r" % label)

                managed = dict(instance_id=instance_id, name="example", state="serving", profile="example",
                               resident_model="Small", origin="managed")
                roles = dict(revision=6, roles=dict(primary=dict(profile_id="example")))
                if not reply.watch:
                    reply.subscribe(reply.status)
                    send_strip(ok=True, result=dict(instances=[]))
                send_strip(event="role", seq=1, data=roles)
                send_strip(event="instance", seq=2, data=managed)
                with open(os.path.join(CONTRACT, "telemetry.json")) as fixture:
                    server_view = json.load(fixture)["telemetry"][0]
                send_strip(event="telemetry", seq=3, data=server_view)
                send_strip(event="turn", seq=4, data=turns["turns"][0])
                expect_strip(scope="Primary · Small", slots="1 of 2 busy", hasMeter=True,
                             sparklineCount=1, reuse="92.2% reused", action="")
                server_view["condition"].update(code="idle", message="Ready")
                server_view["slots"]["busy"]["value"] = 0
                server_view["live"] = []
                send_strip(event="telemetry", seq=5, data=server_view)
                expect_strip(action="Yield GPU")
                expect_badge("Running")
                hands.click(place(ours, "runnerStatusAction", "no yield action"))
                reply("instance.pause", dict(instance_id=instance_id), dict(operation_id="pause-1"))
                paused = dict(managed, state="stopped", pause=dict(method="stop"))
                send_strip(event="instance", seq=6, data=paused)
                expect_strip(action="Resume")
                expect_badge("Paused")
                hands.click(place(ours, "runnerStatusAction", "no resume action"))
                reply("instance.resume", dict(instance_id=instance_id), dict(operation_id="resume-1"))
                send_strip(event="instance", seq=7, data=managed)
                expect_strip(action="Yield GPU")
                expect_badge("Running")
                hands.click(place(ours, "allTab", "All missing"))
                wait_for(ours, lambda s: s["shown"] == "panes", "All not shown with the status row")
                expect_strip(scope="Primary · Small", action="Yield GPU")
                hands.click(place(ours, "runnerStatus", "status row missing"))
                wait_for(ours, lambda s: s["shown"] == "runner", "status row did not open the Runner tab")
                send_strip(event="role", seq=8, data=dict(revision=7, roles=dict(primary=None)))
                wait_for(ours, lambda s: s.get("runnerStatusLine") is None, "removed role stayed visible")
                expect_badge("Running")
                hands.click(place(ours, "runnerManage", "update controls missing"))
                def switch_menu(operations):
                    local = dict(managed, started_by="desktop")
                    reply("status", {}, dict(roles=roles, instances=[local], endpoints=[], operations=operations))
                    reply("profile.list", {}, dict(profiles=[dict(profile_id="example", revision=7),
                                                              dict(profile_id="larger", revision=3)]))
                switch_menu([])
                hands.click(place(ours, "runnerSwitch", "no review switch action"))
                switch_menu([])
                hands.click(place(ours, "runnerReview", "no destination to review"))
                wait_for(ours, lambda s: any("example to larger" in row for row in s["runnerGroups"]),
                         "the review did not show both profiles")
                hands.click(place(ours, "runnerSwitchConfirm", "no explicit idle switch"))
                job = dict(kind="switch", operation_id="swap", phase="waiting", target="primary", waiting_for=["busy-pane"])
                reply("role.switch", dict(role="primary", profile_id="larger", base_revision=6,
                                          instance_id=instance_id, profile_revision=3), job)
                switch_menu([job])
                wait_for(ours, lambda s: any("waiting for busy-pane" in row for row in s["runnerGroups"]),
                         "the pending switch did not say which pane was busy")
                hands.click(place(ours, "runnerManage", "update controls missing"))
                switch_menu([dict(job, phase="failed", waiting_for=[], error=dict(
                    message="load failed", details={"switch": dict(rollback="restored")}))])
                wait_for(ours, lambda s: any("previous server was restored" in row for row in s["runnerGroups"]),
                         "the previous server's recovery was not shown")
                print("%s: Idle switch required confirmation, named the busy pane and reported recovery" % NAME)
                hands.click(place(ours, "runnerManage", "update controls missing"))
                menu(6, dict(profile_id="example"))
                print("%s: Status showed load, speed and reuse, then paused and resumed the right server" % NAME)
                # Both menus have an Edit button. The previous coordinates can
                # still be on disk while the single-profile reply is in flight.
                wait_for(ours, lambda s: not s["runnerLooking"] and "example" in s["runnerGroups"]
                         and "larger" not in s["runnerGroups"] and "runnerEdit" in s["where"],
                         "the single-profile menu did not replace the switch review")
                hands.click(place(ours, "runnerEdit", "no Edit in single-profile menu"))
                profile = dict(schema="dojo.runner.profile.v1", profile_id="example", revision=7, min_runner="1.25.0",
                               model=dict(path="/tmp/model.gguf"), server=dict(kv="q8", slots=1))
                reply("profile.get", dict(profile_id="example"), profile)
                hands.click(place(ours, "runnerContext", "context field missing"))
                hands.type("8192")
                hands.click(place(ours, "runnerMore", "placement page missing"))
                hands.click(place(ours, "runnerCPU", "no CPU expert field"))
                hands.type("auto")
                hands.click(place(ours, "runnerOptions", "no draft check"))
                profile["server"].update(context=dict(mode="fixed", tokens=8192), gpu=dict(mode="auto"), cpu_moe="auto")
                reply("profile.options", dict(profile=profile),
                      dict(fields=[dict(field="server.inkling2_cuda", available="no", reason="Different model")],
                           problems=[], fit_answer="fits"))
                wait_for(ours, lambda s: "Last check · fit fits · nothing saved" in s["runnerGroups"],
                         "no answer for the unsaved draft")
                hands.click(place(ours, "runnerBack", "no way back to context"))
                place(ours, "runnerContext", "context page did not return")
                hands.click(place(ours, "runnerSave", "no Save button"))
                reply("profile.save", dict(base_revision=7, profile=profile), dict(profile, revision=8))
                menu(6, dict(profile_id="example"))
                wait_for(ours, lambda s: any(row.startswith("Saved example.") for row in s["runnerGroups"]),
                         "the profile was not saved")
                print("%s: Edit preserved the model, version and cache format and saved the new context" % NAME)
                if calls(helper) != [ASKED, MACHINE, "ensure --json", ASKED]:
                    failed("the control program was asked more than once for the same connection: %s" % calls(helper))
                print("%s: Manage connected once and assigned a profile at the displayed revision" % NAME)
                hands.click(place(ours, "runnerHub", "no Hub fit editor"))
                hands.click(place(ours, "runnerModel", "no model field"))
                hands.type("org")
                hands.press("slash")
                hands.type("example")
                hands.click(place(ours, "runnerHeaders", "no header check"))
                accepted = dict(model="org/example", revision="a" * 40, files=["model.gguf"])
                reply("fit.check", dict(model="org/example", slots=1, gpu="auto", kv="auto"),
                      dict(question=accepted, source="header", answer="fits", download_bytes=200, free_disk_bytes=999))
                menu(6, dict(profile_id="example"))
                wait_for(ours, lambda s: any(accepted["revision"] in row for row in s["runnerGroups"]),
                         "the revision was not displayed")
                hands.click(place(ours, "runnerDownload", "no explicit download"))
                reply("model.pull", accepted, dict(operation_id="download"))
                job = dict(operation_id="download", kind="pull", phase="done", target=accepted["model"],
                           result=dict(check="size_only", revision=accepted["revision"]))
                reply("status", {}, dict(instances=[], operations=[job]))
                reply("profile.list", {}, dict(profiles=[]))
                wait_for(ours, lambda s: any(row.startswith("Unverified download") for row in s["runnerGroups"]),
                         "a size-only download was not marked unverified")
                print("%s: Hub fit and download were separate and the size-only result remained unverified" % NAME)
                hands.click(place(ours, "runnerVersions", "versions control missing"))
                reply("version.list", {}, dict(versions=[], offers=[dict(version="1.26.0", size_bytes=37128760)]))
                menu(6, dict(profile_id="example"))
                wait_for(ours, lambda s: any("35.4 MiB" in row and "built-in digest" in row for row in s["runnerGroups"]),
                         "the download size or checks were missing")
                hands.click(place(ours, "runnerInstall", "install control missing"))
                reply("version.install", dict(version="1.26.0"), dict(operation_id="op-test", target="1.26.0"))
                job = dict(operation_id="op-test", kind="install", phase="fetching", target="1.26.0",
                           progress=dict(done_bytes=100, total_bytes=37128760))
                reply("status", {}, dict(instances=[], operations=[job]))
                reply("profile.list", {}, dict(profiles=[]))
                wait_for(ours, lambda s: any("100 of 37128760 bytes" in row for row in s["runnerGroups"]),
                         "installation progress missing")
                print("%s: Versions listed the size and checks before the requested install and displayed progress" % NAME)
                hands.click(place(ours, "runnerManage", "update controls missing"))
                settings = dict(managed, started_by="desktop", started_at="first", pid=42, warnings=["context_may_page"],
                                asked=dict(source="profile", context=8192, slots=2, kv="q8", gpu="auto"))
                reply("status", {}, dict(instances=[settings]))
                reply("profile.list", {}, dict(profiles=[]))
                wait_for(ours, lambda s: any("may page" in row for row in s["runnerGroups"]),
                         "the context fallback warning was lost")
                hands.click(place(ours, "runnerSettings", "loaded settings control missing"))
                loaded = dict(settings, effective=dict(started_at="first", pid=42, context=4096, slots=2,
                              device="Local GPU", provenance="done"), differences=[dict(field="context",
                              asked=8192, effective=4096, severity="warning", reason="limited by memory")])
                reply("status", {}, dict(instances=[loaded]))
                wait_for(ours, lambda s: "Warning · limited by memory" in s["runnerGroups"] and
                         "Device · Local GPU" in s["runnerGroups"], "loaded settings or context warning missing")
                print("%s: Loaded settings showed the device and a context warning" % NAME)
                hands.click(place(ours, "runnerManage", "update controls missing"))
                menu(6, dict(profile_id="example"))
                hands.click(place(ours, "runnerHistory", "recent turns control missing"))
                reply("turn.list", dict(instance_id=instance_id, limit=60), turns)
                reply("event.list", dict(instance_id=instance_id, limit=200), events)
                wait_for(ours, lambda s: any("92.2%" in row for row in s["runnerGroups"]), "reuse missing")
                hands.click(place(ours, "runnerDetails", "no turn details"))
                wait_for(ours, lambda s: any("63.14 s for the user" in row for row in s["runnerGroups"])
                         and any("budget_closed" in row for row in s["runnerGroups"]), "turn waits or event missing")
                print("%s: Recent turns showed reuse, waits and the corresponding event" % NAME)
                hands.click(place(ours, "runnerManage", "update controls missing"))
                menu(6, dict(profile_id="example"))
                hands.click(place(ours, "runnerLive", "live readings control missing"))
                query = reply.subscribe(reply.status | {"machine", "event"})
                envelope = dict(schema=query["schema"], id=query["id"])
                with open(os.path.join(CONTRACT, "telemetry.json")) as fixture:
                    sample = json.load(fixture)
                first = dict(envelope, ok=True, result=dict(supervisor=dict(protocol=1), instances=[]))
                event = dict(envelope, event="telemetry", seq=1, data=sample["telemetry"][0])
                machine = dict(envelope, event="machine", seq=2, data=sample["machine"])
                frames = b"".join((json.dumps(obj) + "\n").encode() for obj in [first, event, machine])
                client.sendall(frames[:101])
                client.sendall(frames[101:])
                wait_for(ours, lambda s: any("VRAM" in line for line in s["runnerGroups"])
                         and any("84%" in line for line in s["runnerGroups"]), "live readings missing")
                removed = dict(envelope, event="removed", seq=3,
                               data=dict(object="telemetry", id=event["data"]["instance_id"]))
                client.sendall((json.dumps(removed) + "\n").encode())
                wait_for(ours, lambda s: "No local servers to monitor." in s["runnerGroups"],
                         "a missing server stayed on screen")
                hands.click(place(ours, "allTab", "All missing"))
                reply.subscribe(reply.status)
                send_strip(ok=True, result=dict(roles=roles, instances=[managed]))
                expect_strip(scope="Primary · Small")
                client.shutdown(socket.SHUT_RDWR)
                wait_for(ours, lambda s: s.get("runnerStatusLine") is None, "lost status stayed visible")
                expect_badge("")
                print("%s: Live readings consumed split messages, removed a server and ended on hide" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


def with_a_link(dojo, env, display, folder, hands, port):
    copy, helper = a_copy(dojo, folder, "link")
    elsewhere = os.path.join(folder, "elsewhere")
    with open(elsewhere, "w") as f:
        f.write(STAND_IN)
    os.chmod(elsewhere, 0o755)
    os.symlink(elsewhere, helper)
    ours = os.path.join(folder, "link.json")
    shown = start(copy, env, display, ours, port)
    try:
        up(ours)
        hands.click(place(ours, "runnerTab", "the window has no Runner tab for a dojo-runner that is a link"))
        refused = wait_for(ours, lambda s: s["shown"] == "runner" and len(s["runnerRows"]) == 2, "the tab did not say why the link is not used")
        if "is a link or no regular file, so it is not run" not in refused["runnerRows"][0] or refused["runnerRows"][1] != NOTHING:
            failed("a link to a program: rows %s" % refused["runnerRows"])
        time.sleep(0.5)
        if calls(elsewhere) or calls(helper):
            failed("the program behind the link was run: %s" % (calls(elsewhere) + calls(helper)))
        print("%s: a dojo-runner that is a link is not run, and the tab says so" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


# ---- the card at the top of the tab

GIB = 1073741824
# A stand-in that answers each word from a file of its own: `$0.answer.status`, `$0.answer.ensure`, ...
CARD_STAND_IN = """#!/bin/sh
printf '%s\\n' "$*" >> "$0.calls"
if [ -e "$0.answer.$1" ]; then cat "$0.answer.$1"; else cat "$0.answer"; fi
"""
PICTURES = {}


def picture(name):
    """With DOJO_CHECK_PICTURES set, the private screen as it is now, kept as Xvfb's own frame file."""
    if not PICTURES:
        return
    hands = HANDS[0]
    hands.xtst.XTestFakeMotionEvent(hands.display, -1, 1550, 975, 0)
    hands.x11.XFlush(hands.display)
    time.sleep(0.6)
    PICTURES["n"] += 1
    folder = os.path.join(PICTURES["out"], "%02d-%s" % (PICTURES["n"], name))
    os.makedirs(folder, exist_ok=True)
    shutil.copy(os.path.join(PICTURES["fb"], "Xvfb_screen0"), os.path.join(folder, "Xvfb_screen0"))


def measure(value, state="measured", unit="bytes", reason=None):
    m = dict(unit=unit, at="2026-12-19T10:00:00Z", source="os", state=state)
    if value is not None:
        m["value"] = value
    if reason:
        m["reason"] = reason
    return m


def machine(vram_used):
    off = lambda unit: measure(None, "unavailable", unit, "not watched")
    card = dict(index=0, name="Test GPU", vram_total_bytes=measure(48 * GIB), vram_used_bytes=measure(vram_used * GIB),
                utilization_pct=off("percent"), power_w=off("watts"), temperature_c=off("celsius"))
    return dict(gpus=[card], ram_total_bytes=measure(64 * GIB), ram_available_bytes=measure(40 * GIB),
                load_1m=measure(0.5, unit="load"), cores=measure(16, unit="cores"))


def primary_server(paused):
    held = (lambda n: measure(None, "unavailable", reason="Runner is not running")) if paused else (lambda n: measure(n * GIB))
    def bar(memory, n):
        total, free = (48, 42 if paused else 22) if memory == "vram" else (64, 40)
        other = total - free - (0 if paused else n)
        return dict(memory=memory, device="Test GPU" if memory == "vram" else None, mode="live",
                    total=measure(total * GIB), this_runner=held(n), other=measure(other * GIB), free=measure(free * GIB))

    return dict(name="primary", instance_id="inst-1", condition=dict(code="paused" if paused else "ok",
                                                                     message="Paused" if paused else "Ready", since="now"),
                slots=dict(busy=measure(0, unit="slots"), total=measure(1, unit="slots")),
                memory=dict(bars=[bar("vram", 20), bar("host_ram", 2)]))


class Supervisor:
    """A stand-in supervisor on a private socket. Each connection is served by a thread of its own; every request
    is written down with its connection, and is answered from what the check put in place. Watches are kept, to
    send readings on."""

    def __init__(self, path):
        self.lock = threading.Lock()
        self.requests = []
        self.watches = []
        self.desktops = []
        self.hold_choices = threading.Event()
        self.hold_choices.set()
        self.hold_preview = threading.Event()
        self.hold_preview.set()
        self.answers = {"desktop.hello": {}, "pane.use": {}, "pane.release": {}, "role.set": {}}
        self.previews = {}
        self.initial = {}
        self.next = 0
        self.server = socket.socket(socket.AF_UNIX)
        self.server.bind(path)
        self.server.listen(16)
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with self.lock:
                self.next += 1
                number = self.next
            threading.Thread(target=self.serve, args=(conn, number), daemon=True).start()

    def send(self, conn, msg, **fields):
        try:
            conn.sendall((json.dumps(dict(schema=msg["schema"], id=msg["id"], **fields)) + "\n").encode())
        except OSError:
            pass

    def serve(self, conn, number):
        with conn, conn.makefile("rb") as stream:
            for line in stream:
                msg = json.loads(line)
                op, params = msg["op"], msg["params"]
                with self.lock:
                    self.requests.append((number, op, params))
                if op == "desktop.hello":
                    with self.lock:
                        self.desktops.append(conn)
                if op == "desktop.quit":
                    continue
                if op == "stream.end":
                    with self.lock:
                        self.watches = [(c, m) for c, m in self.watches if c != conn or m["id"] != params["stream"]]
                    self.send(conn, msg, ok=True, result={})
                    continue
                if op == "watch":
                    with self.lock:
                        self.watches.append((conn, msg))
                    topics = params.get("topics", [])
                    self.send(conn, msg, ok=True, result=self.initial if "machine" in topics else
                              dict(roles=self.answers["status"]["roles"], instances=self.answers["status"]["instances"]))
                    continue
                if op == "model.choices":
                    self.hold_choices.wait(timeout=5)
                if op == "fit.preview":
                    self.hold_preview.wait(timeout=10)
                    result = self.previews.get(json.dumps(params, sort_keys=True))
                elif op == "fit.check" and params.get("model") == "org/large:large":
                    result = dict(answer="does_not_fit", disk_short=False,
                                  question=dict(model="org/large:large", revision="b" * 40, files=["large.gguf"]))
                elif op == "profile.save":
                    result = dict(profile_id=params["profile"]["profile_id"], revision=1)
                else:
                    result = self.answers.get(op)
                if result is None:
                    why = 'no operation "model.choices" in this version' if op == "model.choices" else "the check has no answer for %s" % op
                    self.send(conn, msg, ok=False, error=dict(code="invalid_request", message=why))
                else:
                    self.send(conn, msg, ok=True, result=result)

    def push(self, event, data):
        with self.lock:
            watches = [w for w in self.watches if "machine" in w[1]["params"].get("topics", [])]
        for conn, msg in watches:
            self.send(conn, msg, event=event, seq=1, data=data)

    def ops(self):
        with self.lock:
            return [op for _, op, _ in self.requests]

    def asked(self, op):
        with self.lock:
            return [params for _, o, params in self.requests if o == op]

    def connections(self):
        """Each connection's requests, in order."""
        with self.lock:
            out = {}
            for number, op, _ in self.requests:
                out.setdefault(number, []).append(op)
            return out

    def close(self):
        self.server.close()


def model_files(dojo, env, display, folder, hands, port):
    """Exercise the GTK picker against a private inventory, without running a model."""
    # Give this process a private directory handler. Do not start a desktop file manager.
    data = os.path.join(folder, "data")
    os.makedirs(os.path.join(data, "applications"))
    for shared in ("glib-2.0", "mime", "icons"):
        os.symlink("/usr/share/" + shared, os.path.join(data, shared))
    handler = Path(folder, "open-folder")
    with open(os.path.join(data, "applications", "files.desktop"), "w") as f:
        f.write('[Desktop Entry]\nType=Application\nName=Files\nMimeType=inode/directory;\n'
                f'Exec="{handler}" %f\n')
    handler.write_text('#!/bin/sh\necho "$1" >> "$HOME/opened"\n')
    handler.chmod(0o700)
    with open(os.path.join(folder, "mimeapps.list"), "w") as f:
        f.write("[Default Applications]\ninode/directory=files.desktop\n")
    env = dict(env, XDG_CONFIG_HOME=folder, XDG_DATA_HOME=data, XDG_DATA_DIRS=data)
    cache = os.path.join(folder, "download cache")
    os.mkdir(cache)
    copy, helper = a_copy(dojo, folder, "files")
    sock = os.path.join(folder, "files.sock")
    sup = Supervisor(sock)
    with open(os.path.join(CONTRACT, "status.json")) as f:
        look = json.load(f)
    with open(helper, "w") as f:
        f.write(STAND_IN)
    os.chmod(helper, 0o755)
    with open(helper + ".answer", "w") as f:
        f.write(answer(dict(look, socket=sock)))
    sup.initial = dict(telemetry=[], machine=machine(0))
    sup.answers["status"] = dict(roles=dict(revision=1, roles={}), instances=[])
    path = os.path.join(folder, "restored.gguf")
    model = dict(path=path, complete=False, in_cache=False, profiles=["saved"])
    choices = dict(models=[model], profiles=[dict(profile_id="saved", path=path, context="auto")],
                   errors=[], runner_version="1.27.0", cache_root=cache)
    sup.answers["model.choices"] = choices
    ours = os.path.join(folder, "files.json")
    shown = start(copy, dict(env, GSETTINGS_BACKEND="memory"), display, ours, port)
    try:
        def pick(name):
            hands.click(place(ours, "runnerCard:import", "no GGUF link button"))
            wait_for(ours, lambda s: s["windows"] == 2, "file picker did not open")
            # The private X server has no window manager. Keep the pointer over the dialog.
            hands.xtst.XTestFakeMotionEvent(hands.display, -1, 320, 220, 0)
            hands.press("asciitilde", "Shift_L")
            hands.press("slash")
            hands.type(name)
            hands.press("period")
            hands.type("gguf")
            hands.press("End", "Shift_L")
            hands.press("Delete")
            hands.press("Return")
            wait_for(ours, lambda s: s["windows"] == 1, "file picker did not close")

        up(ours)
        hands.click(place(ours, "runnerTab", "Runner missing"))
        wait_for(ours, lambda s: s["runnerCard"]["model"] == path and "files missing" in s["runnerCard"]["studio"]["models"][0][1],
                 "missing profile did not appear")
        with open(path, "wb") as f:
            f.write(b"GGUF")
        cached = os.path.join(folder, "cached.gguf")
        Path(cached).write_bytes(b"GGUF")
        choices["models"] = [dict(model, complete=True, bytes=4),
                             dict(path=cached, complete=True, in_cache=True, bytes=4, profiles=[])]
        sup.previews[json.dumps(dict(profile_id="saved"))] = dict(
            answer="fits", question=dict(model_path=path), fit=dict(model={}), steps=[], estimated_bars=[], missing=[])
        pick("restored")
        wait_for(ours, lambda s: s["runnerCard"]["model"] == path and "files missing" not in s["runnerCard"]["disk"],
                 "the restored file stayed missing", seconds=5)
        wait_for(ours, lambda s: dict(profile_id="saved") in sup.asked("fit.preview"), "restored profile was not checked")
        if sup.asked("profile.save") or sup.asked("role.set"):
            failed("relinking changed the saved profile or default")
        print("%s: the picker refreshed a restored file without duplicating its profile" % NAME)

        new = os.path.join(folder, "new.gguf")
        with open(new, "wb") as f:
            f.write(b"GGUF")
        query = json.dumps(dict(path=new, context="auto"), sort_keys=True)
        sup.previews[query] = dict(answer="incomplete", question=dict(model_path=new), steps=[], estimated_bars=[],
                                   missing=[dict(message="The second part is missing.")])
        pick("new")
        wait_for(ours, lambda s: "second part" in s["runnerCard"].get("linkNotice", ""),
                 "the picker lost the controller's reason", seconds=5)
        if sup.asked("profile.save"):
            failed("the picker saved an unverified file")
        sup.previews[query] = dict(answer="fits", question=dict(model_path=new), steps=[], estimated_bars=[],
                                   missing=[], fit=dict(model={}))
        choices["models"].append(dict(model, path=new, complete=True, bytes=4, profiles=["new"]))
        choices["profiles"].append(dict(profile_id="new", path=new, context="auto"))
        sup.previews[json.dumps(dict(profile_id="new"))] = sup.previews[query]
        pick("new")
        wait_for(ours, lambda s: s["runnerCard"]["model"] == new and "Linked in place" in s["runnerCard"]["linkNotice"],
                 "the saved file did not appear selected")
        saved = sup.asked("profile.save")
        if len(saved) != 1 or saved[0]["profile"]["model"] != dict(path=new) or sup.asked("role.set") or sup.asked("instance.start"):
            failed("linking should save only the selected file and leave Primary alone")
        print("%s: a rejected file showed the reason and a verified file was linked in place" % NAME)

        # A cache entry alone is not a saved profile.
        cached_fit = dict(sup.previews[query], question=dict(model_path=cached))
        sup.previews[json.dumps(dict(path=cached, context="auto"), sort_keys=True)] = cached_fit
        sup.previews[json.dumps(dict(profile_id="cached"))] = cached_fit
        choices["models"][1]["profiles"] = ["cached"]
        choices["profiles"].append(dict(profile_id="cached", path=cached, context="auto"))
        pick("cached")
        wait_for(ours, lambda s: s["runnerCard"]["model"] == cached and "Linked in place" in s["runnerCard"]["linkNotice"],
                 "the cached file was not selected")
        if len(sup.asked("profile.save")) != 2 or sup.asked("profile.save")[-1]["profile"]["model"] != dict(path=cached):
            failed("linking a cached file without a profile skipped registration")

        opened = Path(folder, "opened")
        for key, target in [("folder", folder), ("cacheFolder", cache)]:
            hands.click(place(ours, "runnerCard:" + key, "folder button missing"))
            wait_for(ours, lambda s: opened.exists() and opened.read_text().strip() == target,
                     key + " did not open the correct directory", seconds=5)
            opened.unlink()
        os.rmdir(cache)
        hands.click(place(ours, "runnerCard:cacheFolder", "cache button missing"))
        wait_for(ours, lambda s: s["windows"] == 2, "no error dialog for the missing cache", seconds=5)
        if opened.exists():
            failed("a missing directory reached the file manager")
        hands.xtst.XTestFakeMotionEvent(hands.display, -1, 100, 60, 0)
        hands.press("Escape")
        wait_for(ours, lambda s: s["windows"] == 1, "folder error did not close")
        handler.unlink()
        hands.click(place(ours, "runnerCard:folder", "model folder button missing"))
        wait_for(ours, lambda s: s["windows"] == 2, "file manager launch failure went unnoticed", seconds=5)
        print("%s: both folder buttons opened the right directories and reported missing folders and launch failures" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)
        sup.close()


def card(dojo, env, display, folder, hands, port):
    """The card above the rows: what opening the tab watches, the explicit list, fits and save, and that a choice
    changes nothing."""
    copy, helper = a_copy(dojo, folder, "card")
    with open(helper, "w") as f:
        f.write(CARD_STAND_IN)
    os.chmod(helper, 0o755)
    sock = os.path.join(folder, "card.sock")
    sup = Supervisor(sock)
    with open(os.path.join(CONTRACT, "status.json")) as f:
        look = json.load(f)
    look["socket"] = sock
    with open(helper + ".answer.status", "w") as f:
        f.write(answer(look))
    with open(helper + ".answer.ensure", "w") as f:
        f.write(answer({"socket": sock, "protocol": 1}))
    with open(helper + ".answer", "w") as f:
        f.write(answer({}))
    sup.initial = dict(telemetry=[primary_server(False)], machine=machine(26))
    roles = dict(revision=4, roles=dict(primary=dict(profile_id="coder"), helper=None))
    serving = dict(instance_id="inst-1", name="primary", state="serving", started_by="desktop", profile="coder", origin="managed")
    sup.answers["status"] = dict(roles=roles, instances=[serving], endpoints=[], operations=[])
    models = [dict(path="/m/big.gguf", name="big.gguf", repo="org/big", bytes=40 * GIB, parts=1, complete=True, in_cache=True, profiles=[]),
              dict(path="/m/coder.gguf", name="coder.gguf", repo="org/coder", bytes=18 * GIB, parts=1, complete=True, in_cache=True,
                   profiles=["coder"]),
              dict(path="/m/huge.gguf", name="huge.gguf", repo="org/huge", bytes=90 * GIB, parts=2, complete=True, in_cache=True,
                   profiles=[])]
    sup.answers["model.choices"] = dict(checked_at="2026-12-19T10:00:00Z", runner_version="1.27.0", free_disk_bytes=400 * GIB,
                                        total_disk_bytes=1000 * GIB, cache_root="/cache", models=models, errors=[],
                                        catalog=[dict(spec="org/tiny:tiny", files=["tiny.gguf"], bytes=2 * GIB,
                                                      architecture="qwen3", sparse=False),
                                                 dict(spec="org/large:large", files=["large.gguf"], bytes=12 * GIB,
                                                      architecture="qwen3moe", sparse=True),
                                                 dict(spec="org/mixed:mixed", files=["mixed.gguf"], bytes=8 * GIB,
                                                      architecture="qwen3moe", sparse=True)],
                                        profiles=[dict(profile_id="coder", path="/m/coder.gguf", context="auto", kv="auto", error=None)])

    sup.answers["model.choices"]["catalog"].extend(
        dict(spec=f"org/dense:dense-{i}", files=[f"dense-{i}.gguf"], bytes=3 * GIB, architecture="test", sparse=False)
        for i in range(30))

    def bar(memory, device, total, needed, parts):
        """An estimated bar as the controller writes it from Runner's fit."""
        short = max(0, needed - total)
        return dict(memory=memory, device=device, mode="estimated", total=measure(total * GIB, "estimated"),
                    free=measure(max(0, total - needed) * GIB, "estimated"), budget_bytes=None,
                    short_bytes=short * GIB if short else None, short_message="%d GiB too much" % short if short else None,
                    parts=[dict(code=code, bytes=n * GIB) for code, n in parts])

    # The card has 48 GiB, of which Primary's server holds 20 and others 6: 22 are free. What fits needs less.
    def launch(path, context, *extra):
        return dict(binary="/bin/runner", environment={}, arguments=[
            "--serve", "--port", "PORT", "--parent-pid", "PID", "-m", path, "-c", str(context), *extra])

    def preview(params, verdict, context, chosen, steps, vram=20):
        bars = [bar("vram", "Test GPU", 22, vram, [("weights", vram - 5), ("cache_and_buffers", 5)]),
                bar("host_ram", None, 40, 3, [("host_required", 3)])]
        sup.previews[json.dumps(params, sort_keys=True)] = dict(
            launch=launch(params.get("path", "/m/coder.gguf"), context, "--kv", "q8"),
            answer=verdict, checked_at="2026-12-19T10:04:00Z", runner_version="1.27.0", context=context, kv_format="q8",
            gpu_layers=48, layers=48, chosen=chosen, trained_context=131072, steps=steps, estimated_bars=bars, missing=[],
            fit=dict(refusal=None))

    preview(dict(path="/m/big.gguf", context="auto"), "fits_with_kv", 65536, dict(tokens=65536, kv="q8", may_page=False),
            [dict(context=131072, answer="partial_gpu", kv_format="f16", auto_takes=False),
             dict(context=65536, answer="fits_with_kv", kv_format="q8", auto_takes=True)])
    preview(dict(path="/m/big.gguf", context=131072), "partial_gpu", 131072, None,
            [dict(context=131072, answer="partial_gpu", kv_format="f16", auto_takes=None)], vram=30)
    # Primary's own model: its server holds the memory the fit counts as taken, so no size fits beside it.
    preview(dict(profile_id="coder"), "pages", 16384, dict(tokens=16384, kv="q8", may_page=True), [], vram=24)
    preview(dict(path="/m/huge.gguf", context="auto"), "pages", 16384, dict(tokens=16384, kv="q8", may_page=True), [], vram=60)

    cpu = dict(path="/m/big.gguf", context="auto")
    cuda = dict(cpu, cuda_opt_in=True)
    file_fit = sup.previews[json.dumps(cpu, sort_keys=True)]
    file_fit["cuda_opt_in"] = True
    file_fit["fit"]["model"] = dict(architecture="opt_in_model", sparse=True)
    preview(cuda, "fits", 32768, dict(tokens=32768, kv=None, may_page=False), [], vram=12)
    sup.previews[json.dumps(cuda, sort_keys=True)].update(cuda_opt_in=True, fit=file_fit["fit"])
    ours = os.path.join(folder, "card.json")
    shown = start(copy, env, display, ours, port)
    try:
        up(ours)
        hands.click(place(ours, "runnerTab", "Runner missing"))
        now = wait_for(ours, lambda s: s["runnerCard"]["readings"].startswith("Live from the local supervisor")
                       and len(s["runnerCard"]["bars"]) == 2, "opening the tab did not watch the running supervisor's readings")
        ram, vram = now["runnerCard"]["bars"]
        if (ram["lines"][0], vram["lines"][0]) != ("Runner 2.00 GiB · other 22.00 GiB · available 40.00 GiB of 64.00 GiB",
                                                   "Runner 20.00 GiB · other 6.00 GiB · available 22.00 GiB of 48.00 GiB"):
            failed("the memory with Primary running: %s" % now["runnerCard"]["bars"])
        now = wait_for(ours, lambda s: len(s["runnerCard"]["models"]) == 3,
                       "a running supervisor did not supply the local catalogue on open", seconds=4)
        if calls(helper) != [ASKED] or len(sup.connections()) != 1 or sorted(sup.ops()) != ["model.choices", "status", "watch"]:
            failed("opening the tab must read only, without desktop registration: %s %s" % (calls(helper), sup.connections()))
        if now["runnerCard"]["model"] != "/m/coder.gguf" or now["runnerAdvancedOpen"]:
            failed("opening the tab did not select Primary with Advanced closed")
        busy = primary_server(False)
        busy["slots"]["busy"] = measure(1, unit="slots")
        busy["live"] = [dict(slot=0, phase="decode", prompt_done=32, prompt_tokens=32, generated=12)]
        sup.push("telemetry", busy)
        sup.push("event", dict(event_id="warn1", at="2026-12-18T12:46:12.000Z", severity="warning",
                               code="low_confidence", message="private payload", pane_name="deshi-1"))
        now = wait_for(ours, lambda s: "low_confidence" in s["runnerCard"]["diagnostics"] and
                       "slot 0 · decode · prompt 32/32 · 12 generated" in s["runnerCard"]["diagnostics"].lower(),
                       "the telemetry panel missed live activity")
        if "private payload" in now["runnerCard"]["diagnostics"]:
            failed("raw event details in the telemetry panel")
        picture("open-running")
        print("%s: opening the tab read the catalogue and watched readings without starting anything" % NAME)

        # Paused: Primary's server holds nothing, and says so; running again, its share is back.
        sup.push("telemetry", primary_server(True))
        sup.push("machine", machine(6))
        wanted = "Runner 0 B · other 6.00 GiB · available 42.00 GiB of 48.00 GiB"
        paused = wait_for(ours, lambda s: "primary paused, holds no memory" in s["runnerCard"]["readings"]
                          and s["runnerCard"]["bars"][1]["lines"][0] == wanted, "a paused server was not shown as holding no memory")
        if paused["runnerCard"]["bars"][1]["runner"] != 0 or paused["runnerCard"]["studio"]["meters"][1]["legend"] != ["Runner 0.0", "Other 6.0"]:
            failed("the memory with Primary paused: %s" % paused["runnerCard"]["bars"])
        if "Paused" not in paused["runnerCard"]["diagnostics"] or "12 generated" in paused["runnerCard"]["diagnostics"]:
            failed("the telemetry panel kept a previous request while paused")
        picture("paused")
        sup.push("telemetry", primary_server(False))
        sup.push("machine", machine(26))
        wait_for(ours, lambda s: s["runnerCard"]["bars"][1]["lines"][0].startswith("Runner 20.00 GiB"), "the running share did not come back")
        print("%s: a paused server counts as holding no memory, a running one as its measured share" % NAME)

        # Refresh looks and watches again, and asks nothing else.
        hands.click(place(ours, "runnerRefresh", "no Refresh"))
        wait_for(ours, lambda s: len(calls(helper)) == 2 and len(sup.asked("watch")) >= 2,
                 "Refresh did not look and watch again")
        time.sleep(0.5)
        if calls(helper) != [ASKED, ASKED] or set(sup.ops()) != {"watch", "stream.end", "status", "model.choices"}:
            failed("Refresh asked more than a look and a watch: calls %s, requests %s" % (calls(helper), sup.ops()))
        print("%s: Refresh looked and watched again, and asked nothing else" % NAME)

        # The passive list already has the same three files. Wait for the explicit
        # reply to reach the window so a redraw cannot close the next dropdown.
        previous = wait_for(ours, lambda s: s["runnerCard"]["modelsNote"].startswith("Listed at "),
                            "the passive list did not finish")["runnerCard"]["modelsNote"]
        sup.answers["model.choices"]["checked_at"] = "2026-12-19T10:01:00Z"
        hands.click(place(ours, "runnerCard:list", "no Load local models"))
        listed = wait_for(ours, lambda s: len(s["runnerCard"]["models"]) == 3
                          and s["runnerCard"]["modelsNote"].startswith("Listed at ")
                          and s["runnerCard"]["modelsNote"] != previous,
                          "Load local models did not refresh the listing")
        card_now = listed["runnerCard"]
        if calls(helper) != [ASKED, ASKED, "ensure --json"] or "fit.preview" in sup.ops() or card_now["model"] != "/m/coder.gguf":
            failed("Load local models: calls %s, requests %s, chosen %s" % (calls(helper), sup.ops(), card_now["model"]))
        if card_now["preview"] != ["Fit not checked for this choice. Choose a model or context, or press Recheck selected model."]:
            failed("a listed model was checked without a press: %s" % card_now["preview"])
        picture("listed")
        print("%s: Load local models connected once and listed %s, Primary's model chosen, no fit asked" % (NAME, card_now["models"]))

        def choose(which, key, said, done):
            """Opens a list of the card, moves with `key` and takes the item: the state once `done` says so."""
            before = len(sup.asked("fit.preview"))
            hands.click(place(ours, "runnerCard:" + which, "no %s list" % which))
            time.sleep(0.6)
            hands.press(key)
            hands.press("Return")
            return wait_for(ours, lambda s: len(sup.asked("fit.preview")) == before + 1 and done(s["runnerCard"]), said)

        # A model chosen in its list: that choice is asked about, and nothing is changed.
        hands.click(place(ours, "runnerCard:row0", "no first model"))
        now = wait_for(ours, lambda s: s["runnerCard"]["model"] == "/m/big.gguf" and s["runnerCard"]["preview"]
                       and s["runnerCard"]["preview"][0].startswith("Runner's fit"), "no local fit")
        if sup.asked("fit.preview")[-1] != dict(path="/m/big.gguf", context="auto") or now["runnerCard"]["model"] != "/m/big.gguf":
            failed("choosing big asked %s" % sup.asked("fit.preview"))
        if "Auto takes 65536 tokens, the largest size that fits (131072 did not)." not in now["runnerCard"]["preview"]:
            failed("the preview at Auto: %s" % now["runnerCard"]["preview"])
        if {"profile.save", "role.set", "role.resolve", "instance.start"} & set(sup.ops()):
            failed("a choice changed something: %s" % sup.ops())
        wait_for(ours, lambda s: s["where"]["runnerCard:context"][0] > s["where"]["runnerCard:model"][0] + 150
                 and abs(s["where"]["runnerCard:context"][1] - s["where"]["runnerCard:model"][1]) < 8,
                 "wide setup did not put the two fields side by side", seconds=3)
        picture("model-auto")
        hands.click(place(ours, "runnerCard:cudaOn", "no CUDA opt-in"))
        wait_for(ours, lambda s: "VRAM 12.0" in s["runnerCard"]["studio"]["tiles"], "CUDA did not refresh the estimate")
        if sup.asked("fit.preview")[-1] != cuda:
            failed("the CUDA opt-in asked about a different model")
        hands.click(place(ours, "runnerCard:cudaOff", "no CUDA opt-out"))
        wait_for(ours, lambda s: "VRAM 20.0" in s["runnerCard"]["studio"]["tiles"], "CUDA opt-out did not refresh")
        if sup.asked("fit.preview")[-1] != cpu:
            failed("CUDA leaked into the next question")
        print("%s: switching CUDA on and off refreshed only the selected model" % NAME)
        for theme, dark in (("themeDark", True), ("themeLight", False)):
            hands.click(place(ours, "appearance", "no appearance menu"))
            hands.click(place(ours, theme, "no " + theme))
            wait_for(ours, lambda s: s["dark"] == dark and theme not in s["where"] and
                     s["runnerCard"]["studio"] == now["runnerCard"]["studio"], "theme switch lost the preview")
            if dark:
                picture("model-auto-dark")
        print("%s: switching themes preserved the model, preview and controls" % NAME)

        # A check must not force a wider window, even while the model list and estimates are populated.
        resize(hands, 800, 600)
        wait_for(ours, lambda s: s["where"]["close"][0] < 800 and s["where"]["runnerCard:save"][0] < 730
                 and s["where"]["runnerCard:row0"][1] > s["where"]["runnerCard:save"][1],
                 "Runner did not fit the narrow window")
        wait_for(ours, lambda s: s["where"]["runnerCard:context"][1] > s["where"]["runnerCard:model"][1] + 20,
                 "narrow setup did not stack its fields")
        resize(hands, 1500, 950)
        wait_for(ours, lambda s: s["where"]["close"][0] > 1400 and s["runnerCard"]["model"] == "/m/big.gguf",
                 "resizing lost the checked model")
        print("%s: choosing a model asked Runner's fit about it at Auto and changed nothing" % NAME)

        # A choice that fits is said in one line, with nothing to warn of and Runner's answer in full folded; the
        # main button is in sight without scrolling.
        studio = now["runnerCard"]["studio"]
        if studio["warnings"] or not studio["details"] or not studio["details"][0].startswith("Runner's fit · Fits"):
            failed("the compact choice: warnings %s, details %s" % (studio["warnings"], studio["details"]))
        save = state(ours)["where"].get("runnerCard:save")
        if not save or not 10 < save[1] < SIGHT:
            failed("Set as default model is not in sight at the window's size: %s" % save)
        hands.click(place(ours, "runnerCard:details", "no Fit details"))
        picture("fit-details-open")
        hands.click(place(ours, "runnerCard:details", "no Fit details"))
        print("%s: a fitting choice is one line, Runner's answer in full folds open, and Set as default model is in sight" % NAME)

        # A manual size, then Auto again: each asked, each said in its own words.
        now = choose("context", "Down", "choosing a size did not ask about it",
                     lambda c: c["context"] == "131072" and c["preview"][0].startswith("Runner's fit"))
        if sup.asked("fit.preview")[-1] != dict(path="/m/big.gguf", context=131072):
            failed("choosing 131072 asked %s" % sup.asked("fit.preview")[-1])
        lines = now["runnerCard"]["preview"]
        if not lines[0].startswith("Runner's fit · Fits with some layers on the CPU") or not any(
                line.startswith("A start at a fixed size goes ahead whatever the fit says") for line in lines):
            failed("a fixed size with layers on the CPU: %s" % lines)
        picture("manual-131072")
        now = choose("context", "Home", "going back to Auto did not ask again",
                     lambda c: c["context"] == "auto" and c["preview"][0].startswith("Runner's fit"))
        if sup.asked("fit.preview")[-1] != dict(path="/m/big.gguf", context="auto") or now["runnerCard"]["context"] != "auto" or not any(
                line.startswith("Auto takes 65536 tokens") for line in now["runnerCard"]["preview"]):
            failed("back to Auto: %s, asked %s" % (now["runnerCard"]["preview"], sup.asked("fit.preview")[-1]))
        if {"profile.save", "role.set"} & set(sup.ops()):
            failed("a context choice changed something: %s" % sup.ops())
        print("%s: a manual size and then Auto were each asked about, said in their own words, and changed nothing" % NAME)

        # A renamed Qwen4 file with a training window beyond the runtime limit.
        # Recheck reads the new metadata. Only an explicit manual choice can lift the cap.
        key = json.dumps(cpu, sort_keys=True)
        preview(cpu, "fits", 32768, dict(tokens=32768, kv=None, may_page=False), [])
        wide = dict(cpu, context=1048576, qwen4_extended_context=True)
        preview(wide, "partial_gpu", 1048576, None, [])
        for request, cap in [(cpu, 33215), (wide, 1048576)]:
            ext = request == wide
            sup.previews[json.dumps(request, sort_keys=True)].update(
                trained_context=1048576, extended_context=not ext, cuda_opt_in=False,
                fit=dict(model=dict(architecture="qwen4exp", sparse=True), context=dict(cap=cap)),
                question=dict(model_path=cpu["path"], context_mode="fixed" if ext else "auto",
                              context=1048576 if ext else 32768, qwen4_extended_context=ext))
        hands.click(place(ours, "runnerCard:check", "no selected model check"))
        wait_for(ours, lambda s: any("Auto takes 32768" in l for l in s["runnerCard"]["preview"]),
                 "the normal context was not checked")
        now = choose("context", "Down", "extended context was not asked about",
                     lambda c: c["context"] == "1048576" and c["preview"][0].startswith("Runner's fit"))
        if sup.asked("fit.preview")[-1] != wide or "CPU" not in now["runnerCard"]["studio"]["status"]:
            failed("the extended preview missed the option or hid CPU placement")
        sup.previews[key] = file_fit
        choose("context", "Home", "Auto kept the experimental setting",
               lambda c: any("Auto takes 65536" in l for l in c["preview"]))
        if sup.asked("fit.preview")[-1] != cpu or {"profile.save", "role.set"} & set(sup.ops()):
            failed("switching back to Auto did not clear the extended choice")
        print("%s: only the explicit extended size raised the cap, mixed placement was visible" % NAME)

        # Check fits: every model at Auto; a model where no preset fits is never shown as fitting.
        before = len(sup.asked("fit.preview"))
        hands.click(place(ours, "runnerCard:checkAll", "no Check fits"))
        checked = wait_for(ours, lambda s: len(sup.asked("fit.preview")) == before + 3 and not any(
            a["id"] == "stopChecks" for a in s["runnerCard"]["actions"]) and not any(
            "fit not checked" in title for title in s["runnerCard"]["models"]), "Check fits did not check every model")
        titles = checked["runnerCard"]["models"]
        if not (titles[0].startswith("big.gguf") and "fits, Auto 65536" in titles[0]
                and titles[1].startswith("coder.gguf") and "Needs 2.00 GiB more VRAM" in titles[1] and "fits," not in titles[1]
                and titles[2].startswith("huge.gguf") and "Needs 38.00 GiB more VRAM" in titles[2]):
            failed("after Check fits: %s" % titles)
        picture("checked")
        print("%s: Check fits asked about each model; one where no preset fits is not shown as fitting" % NAME)

        # A row of the list chooses its model too. What Primary serves now is loaded already; a model where no
        # preset fits offers no quick start.
        before = len(sup.asked("fit.preview"))
        hands.click(place(ours, "runnerCard:row1", "no second model row"))
        coder = wait_for(ours, lambda s: len(sup.asked("fit.preview")) == before + 1 and s["runnerCard"]["model"] == "/m/coder.gguf"
                         and s["runnerCard"]["studio"]["status"] == "Already loaded", "the row of Primary's model did not say it is loaded")
        if sup.asked("fit.preview")[-1] != dict(profile_id="coder") or coder["runnerCard"]["studio"]["primary"] != dict(id="loaded", enabled=False):
            failed("the row for coder: asked %s, main button %s" % (sup.asked("fit.preview")[-1], coder["runnerCard"]["studio"]["primary"]))
        hands.click(place(ours, "runnerCard:row2", "no third model row"))
        huge = wait_for(ours, lambda s: len(sup.asked("fit.preview")) == before + 2 and s["runnerCard"]["model"] == "/m/huge.gguf"
                        and s["runnerCard"]["studio"]["status"].startswith("No preset size fits in memory now"),
                        "a model where no preset fits was not said so")
        if huge["runnerCard"]["studio"]["primary"] != dict(id="save", enabled=False):
            failed("a choice where no preset fits offered a quick start: %s" % huge["runnerCard"]["studio"]["primary"])
        picture("row-no-fit")
        hands.click(place(ours, "runnerCard:row0", "no first model row"))
        wait_for(ours, lambda s: s["runnerCard"]["model"] == "/m/big.gguf" and s["runnerCard"]["studio"]["status"].startswith("Fits"),
                 "the first row did not choose big again")
        studio = state(ours)["runnerCard"]["studio"]
        if studio["tiles"] != ["RAM 3.0", "VRAM 20.0", "Disk 40.0"] or studio["meters"][2]["legend"] != ["Used 600.0"]:
            failed("the Studio figures for big: %s" % studio)
        print("%s: rows of the list choose their model; tiles show Runner's estimate and the disk its use" % NAME)

        # Set as default model: one press saves a profile for the file and sets Primary. Nothing starts.
        save = next(a for a in checked["runnerCard"]["actions"] if a["id"] == "save")
        if not save["enabled"]:
            failed("Set as default model is off for a choice that fits: %s" % checked["runnerCard"])
        after = dict(sup.answers["status"], roles=dict(revision=5, roles=dict(primary=dict(profile_id="big"), helper=None)))
        sup.answers["role.set"] = {}
        sup.answers["status"] = after
        models[0]["profiles"] = ["big"]
        sup.answers["model.choices"]["profiles"].append(
            dict(profile_id="big", path="/m/big.gguf", context="auto", kv="auto", error=None))
        sup.answers["profile.list"] = dict(profiles=[dict(profile_id="big", revision=1)])
        file_fit = sup.previews[json.dumps(dict(path="/m/big.gguf", context="auto"), sort_keys=True)]
        sup.previews[json.dumps(dict(profile_id="big"), sort_keys=True)] = dict(
            file_fit, question=dict(profile_id="big", revision=1))
        sup.answers["role.resolve"] = dict(wait="load-big")
        hands.click(place(ours, "runnerCard:save", "no Set as default model"))
        saved = wait_for(ours, lambda s: s["runnerCard"]["receipt"][:1] == [
            "Saved profile big and made it Primary for new panes. Nothing was started."], "Set as default model did not save")
        doc = sup.asked("profile.save")[-1]["profile"]
        if (doc["profile_id"], doc["model"], doc["server"]) != ("big", dict(path="/m/big.gguf"), dict(
                slots=1, context=dict(mode="auto"))):
            failed("the saved profile: %s" % doc)
        if sup.asked("role.set")[-1] != dict(role="primary", profile_id="big", base_revision=4):
            failed("Primary was set with %s" % sup.asked("role.set"))
        if {"role.resolve", "instance.start", "instance.stop", "role.switch"} & set(sup.ops()) or saved["runnerAdvancedOpen"]:
            failed("a save started or stopped something: %s" % sup.ops())
        picture("saved")
        print("%s: Set as default model saved profile big with Auto and set Primary at revision 4; nothing started" % NAME)

        # The file preview predates the saved profile. Start needs a fit for that profile at its own revision.
        wait_for(ours, lambda s: s["runnerCard"]["studio"]["primary"] == dict(id="start", enabled=True),
                 "no Start Primary after saving")
        hands.click(place(ours, "runnerCard:start", "no Start Primary"))
        started = wait_for(ours, lambda s: any(line.startswith(("Starting Primary", "Not started"))
                           for line in s["runnerCard"]["receipt"]), "no answer to Start Primary")
        if sup.asked("role.resolve") != [dict(role="primary", base_revision=5)]:
            failed("Start after saving: %s, requests %s" % (started["runnerCard"]["receipt"], sup.asked("role.resolve")))
        sup.answers["profile.list"]["profiles"][0]["revision"] = 2
        hands.click(place(ours, "runnerCard:start", "no Start Primary after profile edit"))
        wait_for(ours, lambda s: any("changed since its fit was checked" in line for line in s["runnerCard"]["receipt"]),
                 "Start did not refuse a profile edited after its fit")
        if len(sup.asked("role.resolve")) != 1:
            failed("a profile edited after its fit was started")
        print("%s: Start used the new Primary and refused a subsequent profile edit" % NAME)

        # Exercise the actual header controls against the live watch ID, even after
        # selecting a different model. No force flag or instance name substitution.
        for button, op, paused in [("pause", "instance.pause", True), ("play", "instance.resume", False)]:
            sup.answers[op] = dict(operation_id="operation")
            hands.click(place(ours, "runnerCard:" + button, "no " + button))
            wait_for(ours, lambda s: sup.asked(op) and not s["runnerLooking"], button + " did not finish")
            if sup.asked(op) != [dict(instance_id="inst-1")]:
                failed("wrong control target: %s" % sup.asked(op))
            sup.push("telemetry", primary_server(paused))
            wait_for(ours, lambda s: s["runnerCard"]["studio"]["header"][1] == ("Paused" if paused else "Running"),
                     "header did not follow " + button)
        if "runnerCard:stop" in state(ours)["where"] or sup.asked("instance.stop"):
            failed("the header still offers a second way to stop the server")
        print("%s: Play and Pause targeted the watched server" % NAME)

        hands.click(place(ours, "runnerCard:discover", "no Discover tab"))
        # Scroll well beyond the old first page and check a control redraw keeps the offset.
        wait_for(ours, lambda s: len(s["runnerCard"]["catalog"]) == 33, "catalogue was truncated")
        at = place(ours, "runnerCard:catalog", "no scrollable catalogue")
        wheel(hands, (at[0], at[1] - 90), True)
        wait_for(ours, lambda s: s["runnerCard"]["catalogOffset"] > 40, "the catalogue did not scroll", seconds=4)
        time.sleep(.5)
        offset = state(ours)["runnerCard"]["catalogOffset"]
        picture("catalog-scroll")
        hands.click(place(ours, "runnerCard:cudaOn", "no global CUDA preference"))
        wait_for(ours, lambda s: "runnerCard:cudaOff" in s["where"] and abs(s["runnerCard"]["catalogOffset"] - offset) < 3,
                 "changing CUDA lost the catalogue position")
        # No catalogue contact until the owner asks. Confirm exact files before download.
        if sup.asked("fit.check") or sup.asked("model.pull"):
            failed("opening the catalogue contacted the Hub")
        pinned = dict(model="org/mixed:mixed", revision="a" * 40, files=["mixed.gguf"])
        # A native expert split has a fixed cache and no GPU layer count.
        native = dict(file_fit, launch=launch("MODEL_DIR/mixed.gguf", 65536), answer="fits", kv_format="fp8", gpu_layers=None, cuda_opt_in=False,
                      chosen=dict(tokens=65536, kv=None, may_page=False),
                      steps=[dict(context=65536, answer="fits", kv_format="fp8", auto_takes=True)],
                      estimated_bars=[bar("vram", "Test GPU", 22, 5, [("weights", 4), ("cache_and_buffers", 1)]),
                                      bar("host_ram", None, 40, 4, [("host_required", 4)])],
                      fit=dict(verdict=dict(plan="device"), model=dict(architecture="test", sparse=True),
                               plans=dict(device=dict(placement=dict(experts_on_host="exps_warm_mlock")))))
        native["estimated_bars"][0]["budget_bytes"] = 22 * GIB
        sup.answers["fit.check"] = dict(native, disk_short=False, download_bytes=8 * GIB,
                                         question=dict(pinned, context_mode="auto", context=65536,
                                                       inkling2_cuda=False, qwen4_extended_context=False))
        hands.click(place(ours, "runnerCard:search", "no model search"))
        for letter in "mix":
            hands.press(letter)
            time.sleep(.25)
        wait_for(ours, lambda s: s["runnerCard"]["catalog"] == ["mixed"], "search lost focus between letters")
        hands.press("Escape")
        wait_for(ours, lambda s: len(s["runnerCard"]["catalog"]) == 33, "search did not clear")
        hands.click(place(ours, "runnerCard:MoE", "no model type filter"))
        wait_for(ours, lambda s: s["runnerCard"]["catalog"] == ["large", "mixed"] and s["runnerCard"]["catalogOffset"] == 0,
                 "MoE filter did not filter the catalogue")
        hands.click(place(ours, "runnerCard:row1", "no mixed model"))
        wait_for(ours, lambda s: "runnerCard:checkOnline" in s["where"], "no explicit online check offered")
        if sup.asked("fit.check") or sup.asked("model.pull"):
            failed("browsing contacted the Hub")
        hands.click(place(ours, "runnerCard:verifyCatalog", "no header check"))
        wait_for(ours, lambda s: "runnerCard:download" in s["where"] and "runnerCard:verifyCatalog" in s["where"],
                 "the batch did not finish")
        hands.click(place(ours, "runnerCard:confirmed", "no verified filter"))
        wait_for(ours, lambda s: s["runnerCard"]["catalog"] == ["mixed"], "verified filter kept a rejected model")
        opts = dict(context="auto", cuda_opt_in=True, qwen4_extended_context=False)
        probes = [dict(model=name, preview=opts) for name in ("org/large:large", "org/mixed:mixed")]
        if sup.asked("fit.check") != probes or sup.asked("model.pull"):
            failed("wrong online plan: %s" % sup.asked("fit.check"))
        def shows_split(s):
            view = s["runnerCard"]["studio"]
            return "GPU + RAM" in view["status"] and view["tiles"] == ["RAM 4.0", "VRAM 5.0", "Disk 8.0"]

        wait_for(ours, shows_split, "Discover lost the host experts or one of the memory pools")
        wait_for(ours, lambda s: s["runnerCard"]["command"] ==
                 "/bin/runner --serve --port PORT --parent-pid PID -m MODEL_DIR/mixed.gguf -c 65536",
                 "Discover did not show the checked launch command")
        picture("online-review")
        # A failed attempt returns to the catalogue with a readable error.
        sup.answers["model.pull"] = dict(operation_id="failed-attempt")
        hands.click(place(ours, "runnerCard:download", "no verified download button"))
        wait_for(ours, lambda s: sup.asked("model.pull") and s["runnerCard"]["transfers"], "no pending request")
        sup.answers["operation.cancel"] = dict(operation_id="failed-attempt")
        sup.push("operation", dict(operation_id="failed-attempt", kind="pull", target="org/mixed:mixed", phase="fetching"))
        hands.click(place(ours, "runnerCard:cancelDownload", "no cancel on a running transfer"))
        wait_for(ours, lambda s: sup.asked("operation.cancel") == [dict(operation_id="failed-attempt")],
                 "cancel did not target the displayed transfer")
        # A failure can win the race with cancellation.
        sup.push("operation", dict(operation_id="failed-attempt", kind="pull", target="org/mixed:mixed",
                                   phase="failed", error=dict(message="The disk is full")))
        wait_for(ours, lambda s: not s["runnerCard"]["transfers"] and "runnerCard:retry" in s["where"]
                 and "disk is full" in s["runnerCard"]["downloadNotice"], "no visible error or no retry after failure")
        sup.answers["model.pull"] = dict(operation_id="download")
        hands.click(place(ours, "runnerCard:retry", "no retry button"))
        wait_for(ours, lambda s: len(sup.asked("model.pull")) == 2 and s["runnerCard"]["transfers"]
                 and not s["runnerCard"]["catalog"] and not s["runnerAdvancedOpen"]
                 and "runnerCard:download" not in s["where"], "the request did not move to Local models")
        if sup.asked("model.pull") != [pinned] * 2:
            failed("the download changed the reviewed revision or files")
        op = dict(operation_id="download", kind="pull", target="org/mixed:mixed")
        sup.push("operation", dict(op, phase="fetching", progress=dict(done_bytes=2 * GIB, total_bytes=8 * GIB)))
        transferring = wait_for(ours, lambda s: any(t["title"] == "mixed" and "25%" in t["detail"] and t["fraction"] == .25
                                  for t in s["runnerCard"]["transfers"]), "no inline progress for the download")
        if not {"runnerCard:folder", "runnerCard:cacheFolder"} <= set(transferring["where"]):
            failed("the selected model and download cache should both have folder buttons")
        picture("downloading")
        sup.push("operation", dict(op, phase="fetching", progress=dict(done_bytes=8 * GIB, total_bytes=8 * GIB)))
        wait_for(ours, lambda s: any("Verifying" in t["detail"] for t in s["runnerCard"]["transfers"]),
                 "100% must not count as a completed download")
        sup.answers["model.choices"]["models"].append(dict(path="/cache/mixed.gguf", name="mixed.gguf", repo="org/mixed",
                                                           bytes=8 * GIB, parts=1, complete=True, in_cache=True, profiles=[]))
        sup.hold_choices.clear()
        downloaded = dict(path="/cache/mixed.gguf", context="auto", cuda_opt_in=True)
        sup.previews[json.dumps(downloaded, sort_keys=True)] = dict(native, launch=launch(downloaded["path"], 65536))
        sup.push("operation", dict(op, phase="done", result=dict(check="sha256", revision="a" * 40, path=downloaded["path"])))
        waiting = wait_for(ours, lambda s: "Checksum verified" in s["runnerCard"]["downloadNotice"],
                           "no verification result")
        if not waiting["runnerCard"]["transfers"] or waiting["runnerCard"]["catalog"]:
            failed("the model was offered for download again while refreshing the inventory")
        sup.hold_choices.set()
        wait_for(ours, lambda s: not s["runnerCard"]["transfers"] and not s["runnerCard"]["catalog"]
                 and s["runnerCard"]["model"] == downloaded["path"] and sup.asked("fit.preview")[-1] == downloaded
                 and "Checksum verified" in s["runnerCard"]["downloadNotice"]
                 and any("mixed" in row[0] for row in s["runnerCard"]["studio"]["models"]),
                 "the verified file did not get a local recheck")
        wait_for(ours, shows_split, "the local split differs from the checked download")
        wait_for(ours, lambda s: s["runnerCard"]["command"].endswith("-m /cache/mixed.gguf -c 65536"),
                 "the launch command did not switch to the checked local file")
        print("%s: catalog filter, explicit check, pinned download, live progress and local inventory" % NAME)

        # Pause the previous server, then load the checked download without
        # changing the default or reconnecting existing panes.
        sup.push("telemetry", primary_server(True))
        wait_for(ours, lambda s: s["runnerCard"]["studio"]["primary"] == dict(id="run", enabled=True),
                 "no direct start for a verified local file")
        before_default = list(sup.asked("role.set"))
        sup.answers["instance.start"] = dict(operation_id="temporary")
        hands.click(place(ours, "runnerCard:run", "no direct Start model button"))
        wait_for(ours, lambda s: sup.asked("instance.start") == [dict(name="mixed", profile="mixed")]
                 and "Default unchanged" in " ".join(s["runnerCard"]["receipt"]), "direct start did not load the checked profile")
        if sup.asked("role.set") != before_default or sup.asked("role.switch"):
            failed("a direct start changed the default")
        print("%s: a checked file starts independently of the default" % NAME)

        # A previous controller may survive the app update. Keep the last list and explain how to reconnect.
        choices = sup.answers.pop("model.choices")
        hands.click(place(ours, "runnerCard:list", "no Load local models after save"))
        wait_for(ours, lambda s: "older controller" in s["runnerCard"]["modelsNote"]
                 and any("dojo runner shutdown" in w for w in s["runnerCard"]["studio"]["warnings"]),
                 "an old controller did not give actionable advice")
        # Simulate that shutdown. The updated helper returns a different socket on the next ensure.
        with sup.lock:
            for conn in sup.desktops:
                if conn.fileno() >= 0:
                    conn.shutdown(socket.SHUT_RDWR)
        os.unlink(sock)
        next_sock = sock + ".new"
        replacement = Supervisor(next_sock)
        try:
            replacement.initial = dict(telemetry=[primary_server(True)], machine=machine(6))
            replacement.answers["status"] = sup.answers["status"]
            replacement.answers["model.choices"] = dict(choices, runner_version=None, models=[], profiles=[])
            with open(helper + ".answer.ensure", "w") as f:
                f.write(answer({"socket": next_sock, "protocol": 1}))
            hands.click(place(ours, "runnerCard:list", "no retry button"))
            wait_for(ours, lambda s: "No local models found" in s["runnerCard"]["modelsNote"]
                     and not s["runnerCard"]["models"], "Load local models did not recover after controller shutdown")
            wait_for(ours, lambda s: s["runnerCard"]["studio"]["header"][1] == "Paused"
                     and "watch" in replacement.ops(), "reconnecting kept the previous server's live status")
            if (len(replacement.connections()) != 1
                    or set(replacement.ops()) - {"stream.end"} != {"status", "model.choices", "watch"}
                    or len(replacement.asked("watch")) != len(replacement.asked("stream.end")) + 1):
                failed("reconnecting started something other than a catalogue and watch: %s" % replacement.ops())
            print("%s: old controller explained, Load local models reconnected and showed an empty cache without a start" % NAME)
            replacement.answers["version.check"] = dict(version="1.27.0", size_bytes=12 * 1024 * 1024,
                                                          installed=False, built_in_digest=True)
            replacement.answers["profile.list"] = dict(profiles=[])
            hands.click(place(ours, "runnerCard:versions", "no first-run release check"))
            wait_for(ours, lambda s: "runnerCard:install" in s["where"] and
                     any("12.0 MiB" in row and "built-in digest" in row for row in s["runnerCard"]["receipt"]),
                     "version, download size and verification were not shown for review")
            if replacement.asked("version.install"):
                failed("checking the release installed it")
            replacement.answers["version.install"] = dict(operation_id="install")
            hands.click(place(ours, "runnerCard:install", "no reviewed install"))
            wait_for(ours, lambda s: replacement.asked("version.install") == [dict(version="1.27.0")],
                     "the reviewed release was not used")
            print("%s: first install named a version and checks before the install press" % NAME)
        finally:
            replacement.close()
    finally:
        RUNNING[:] = []
        end(shown)
        sup.close()


def main():
    arguments = [a for a in sys.argv[1:] if a != "--required"]
    required = "--required" in sys.argv[1:]
    if len(arguments) != 1:
        print(__doc__)
        sys.exit(2)
    dojo = os.path.abspath(arguments[0])
    if not os.access(dojo, os.X_OK):
        skipped("Dojo's Ubuntu window is not built here (%s)" % dojo, required)
    if os.path.lexists(os.path.join(os.path.dirname(dojo), "dojo-runner")):
        skipped("a dojo-runner is beside the window's program, and this check runs none but its own stand-in", required)
    xvfb = os.environ.get("XVFB") or shutil.which("Xvfb")
    if not xvfb or not os.access(xvfb, os.X_OK):
        skipped("there is no private X server here (Xvfb on the PATH, or named with XVFB=)", required)

    folder = tempfile.mkdtemp(prefix="dojo-runner-check-")
    server = None
    try:
        env = {"PATH": "/usr/bin:/bin", "HOME": folder, "TMPDIR": folder}
        read_end, write_end = os.pipe()
        # A screen the whole window fits on (it opens at 1500 by 950), so that no control is off the screen.
        pictures = os.environ.get("DOJO_CHECK_PICTURES")
        more = []
        if pictures:
            # Pictures of the card's states for a reader: Xvfb's frame file, copied at each step.
            PICTURES.update(out=pictures, fb=os.path.join(folder, "fb"), n=0)
            os.mkdir(PICTURES["fb"])
            more = ["-fbdir", PICTURES["fb"]]
        server = subprocess.Popen([xvfb, "-displayfd", str(write_end), "-screen", "0", "1600x1000x24", "-nolisten", "tcp"] + more,
                                  pass_fds=[write_end], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.close(write_end)
        number = b""
        until = time.time() + 20
        while not number.endswith(b"\n") and time.time() < until and server.poll() is None:
            number += os.read(read_end, 16)
        os.close(read_end)
        if not number.strip().isdigit():
            skipped("the private X server did not start (%s)" % xvfb, required)
        display = ":" + number.decode().strip()
        try:
            hands = Hands(display)
        except OSError as error:
            skipped("real clicks and keys cannot be sent here: %s" % error, required)
        HANDS[:] = [hands]
        port = os.environ.get("DOJO_CHECK_PORT", "7794")
        without_the_program(dojo, env, display, folder, port)
        with_a_stand_in(dojo, env, display, folder, hands, port)
        with_a_link(dojo, env, display, folder, hands, port)
        starting(dojo, env, display, folder, hands, port)
        managing(dojo, env, display, folder, hands, port)
        model_files(dojo, env, display, folder, hands, port)
        card(dojo, env, display, folder, hands, port)
        # The previous selection is our own fixture. Only remove it after
        # confirming that the window left it and its folder unchanged.
        old = os.path.join(folder, ".dojo", "runner")
        with open(os.path.join(old, "model"), "rb") as choice:
            if choice.read() != b"org/old:Q8_0\n":
                failed("the old model changed")
        os.unlink(os.path.join(old, "model"))
        os.rmdir(old)
        # Nothing of the control plane was made in the home the window ran with.
        made = [name for name in (".dojo/run", ".dojo/runner", ".dojo/runner-control") if os.path.lexists(os.path.join(folder, name))]
        if made:
            failed("the window's looks made %s in its home" % made)
        print("%s: ok" % NAME)
    finally:
        end(server)
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    main()
