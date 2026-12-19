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
import shutil
import socket
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "bocka", "Tests", "gtk"))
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


def place(path, name, said):
    return wait_for(path, lambda s: name in s["where"], said)["where"][name]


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
                def reply(op, params, value):
                    msg = json.loads(stream.readline())
                    if (msg["schema"], msg["op"], msg["params"]) != ("dojo.runner.v1", op, params):
                        failed("unexpected request %s" % msg)
                    out = dict(schema=msg["schema"], id=msg["id"], ok=True, result=value)
                    client.sendall((json.dumps(out) + "\n").encode())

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
                ready = wait_for(ours, lambda s: not s["runnerLooking"] and "runnerStartPrimary" in s["where"], "Start Primary gone")
                hands.click(ready["where"]["runnerStartPrimary"])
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
                def reply(op, params, value):
                    msg = json.loads(stream.readline())
                    if (msg["schema"], msg["op"], msg["params"]) != ("dojo.runner.v1", op, params):
                        failed("unexpected request %s" % msg)
                    out = dict(schema=msg["schema"], id=msg["id"], ok=True, result=value)
                    client.sendall((json.dumps(out) + "\n").encode())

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
                ready = wait_for(ours, lambda s: not s["runnerLooking"] and
                                 "Primary · Choose a profile below" in s["runnerGroups"] and
                                 "runnerChoice" in s["where"], "profile choice missing")
                hands.click(ready["where"]["runnerChoice"])
                reply("role.set", dict(role="primary", profile_id="example", base_revision=5), {})
                menu(6, dict(profile_id="example"))
                wait_for(ours, lambda s: "Primary · example" in s["runnerGroups"], "the role did not change")
                # The compact status row has its own read-only watch while the
                # window is visible. It should not need a hardware sample.
                strip, _ = server.accept()
                strip.settimeout(4)
                with strip.makefile("rb") as incoming:
                    watch = json.loads(incoming.readline())
                if watch["op"] != "watch" or set(watch["params"]["topics"]) != {
                        "role", "instance", "endpoint", "operation", "telemetry", "turn"}:
                    failed("unexpected status row subscription")

                def send_strip(**fields):
                    frame = dict(schema=watch["schema"], id=watch["id"], **fields)
                    strip.sendall((json.dumps(frame) + "\n").encode())

                def expect_strip(**fields):
                    wait_for(ours, lambda s: all((s.get("runnerStatusLine") or {}).get(k) == v
                                                for k, v in fields.items()), "status row missing %s" % fields)

                def expect_badge(label):
                    wait_for(ours, lambda s: s.get("runnerBadge") == label,
                             "Runner tab did not show %r" % label)

                managed = dict(instance_id=instance_id, name="example", state="serving", profile="example",
                               resident_model="Small", origin="managed")
                roles = dict(revision=6, roles=dict(primary=dict(profile_id="example")))
                send_strip(ok=True, result=dict(roles=roles, instances=[managed]))
                with open(os.path.join(CONTRACT, "telemetry.json")) as fixture:
                    server_view = json.load(fixture)["telemetry"][0]
                send_strip(event="telemetry", seq=1, data=server_view)
                send_strip(event="turn", seq=2, data=turns["turns"][0])
                expect_strip(scope="Primary · Small", slots="1 of 2 busy", hasMeter=True,
                             sparklineCount=1, reuse="92.2% reused", action="")
                server_view["condition"].update(code="idle", message="Ready")
                server_view["slots"]["busy"]["value"] = 0
                server_view["live"] = []
                send_strip(event="telemetry", seq=3, data=server_view)
                expect_strip(action="Yield GPU")
                expect_badge("Running")
                hands.click(place(ours, "runnerStatusAction", "no yield action"))
                reply("instance.pause", dict(instance_id=instance_id), dict(operation_id="pause-1"))
                paused = dict(managed, state="stopped", pause=dict(method="stop"))
                send_strip(event="instance", seq=4, data=paused)
                expect_strip(action="Resume")
                expect_badge("Paused")
                hands.click(place(ours, "runnerStatusAction", "no resume action"))
                probe, _ = server.accept()
                probe.settimeout(4)
                main = client, stream
                with probe, probe.makefile("rb") as reader:
                    client, stream = probe, reader
                    reply("desktop.hello", {}, {})
                    reply("instance.resume", dict(instance_id=instance_id), dict(operation_id="resume-1"))
                    if json.loads(stream.readline())["op"] != "desktop.quit":
                        failed("resume probe left the desktop open")
                client, stream = main
                send_strip(event="instance", seq=5, data=managed)
                expect_strip(action="Yield GPU")
                expect_badge("Running")
                hands.click(place(ours, "allTab", "All missing"))
                wait_for(ours, lambda s: s["shown"] == "panes", "All not shown with the status row")
                expect_strip(scope="Primary · Small", action="Yield GPU")
                hands.click(place(ours, "runnerStatus", "status row missing"))
                wait_for(ours, lambda s: s["shown"] == "runner", "status row did not open the Runner tab")
                send_strip(event="role", seq=6, data=dict(revision=7, roles=dict(primary=None)))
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
                fresh = wait_for(ours, lambda s: not s["runnerLooking"] and "example" in s["runnerGroups"]
                                 and "larger" not in s["runnerGroups"] and "runnerEdit" in s["where"],
                                 "the single-profile menu did not replace the switch review")
                hands.click(fresh["where"]["runnerEdit"])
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
                probe, _ = server.accept()
                probe.settimeout(4)
                main = client, stream
                with probe, probe.makefile("rb") as reader:
                    client, stream = probe, reader
                    reply("desktop.hello", {}, {})
                    reply("profile.options", dict(profile=profile),
                          dict(fields=[dict(field="server.inkling2_cuda", available="no", reason="Different model")],
                               problems=[], fit_answer="fits"))
                    if json.loads(stream.readline())["op"] != "desktop.quit":
                        failed("draft check kept the probe open")
                client, stream = main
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
                probe, _ = server.accept()
                probe.settimeout(4)
                main = client, stream
                with probe, probe.makefile("rb") as reader:
                    client, stream = probe, reader
                    reply("desktop.hello", {}, {})
                    reply("fit.check", dict(model="org/example", slots=1, gpu="auto", kv="auto"),
                          dict(question=accepted, source="header", answer="fits", download_bytes=200, free_disk_bytes=999))
                    if json.loads(stream.readline())["op"] != "desktop.quit":
                        failed("fit probe left the desktop open")
                client, stream = main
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
                probe, _ = server.accept()
                probe.settimeout(4)
                main = client, stream
                with probe, probe.makefile("rb") as reader:
                    client, stream = probe, reader
                    reply("desktop.hello", {}, {})
                    reply("version.list", {}, dict(versions=[], offers=[dict(version="1.26.0", size_bytes=37128760)]))
                    if json.loads(stream.readline())["op"] != "desktop.quit":
                        failed("version probe left the desktop open")
                client, stream = main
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
                probe, _ = server.accept()
                probe.settimeout(4)
                main = client, stream
                with probe, probe.makefile("rb") as reader:
                    client, stream = probe, reader
                    reply("desktop.hello", {}, {})
                    reply("turn.list", dict(instance_id=instance_id, limit=60), turns)
                    reply("event.list", dict(instance_id=instance_id, limit=200), events)
                    if json.loads(stream.readline())["op"] != "desktop.quit":
                        failed("turn probe left the desktop open")
                client, stream = main
                wait_for(ours, lambda s: any("92.2%" in row for row in s["runnerGroups"]), "reuse missing")
                hands.click(place(ours, "runnerDetails", "no turn details"))
                wait_for(ours, lambda s: any("63.14 s for the user" in row for row in s["runnerGroups"])
                         and any("budget_closed" in row for row in s["runnerGroups"]), "turn waits or event missing")
                print("%s: Recent turns showed reuse, waits and the corresponding event" % NAME)
                hands.click(place(ours, "runnerManage", "update controls missing"))
                menu(6, dict(profile_id="example"))
                hands.click(place(ours, "runnerLive", "live readings control missing"))
                observer, _ = server.accept()
                with observer, observer.makefile("rb") as watch_file:
                    observer.settimeout(5)
                    query = json.loads(watch_file.readline())
                    if query["op"] != "watch" or query["params"] != dict(topics=["telemetry", "machine"]):
                        failed("expected one read-only watch on a separate socket")
                    envelope = dict(schema=query["schema"], id=query["id"])
                    with open(os.path.join(CONTRACT, "telemetry.json")) as fixture:
                        sample = json.load(fixture)
                    first = dict(envelope, ok=True, result=dict(supervisor=dict(protocol=1), instances=[]))
                    event = dict(envelope, event="telemetry", seq=1, data=sample["telemetry"][0])
                    machine = dict(envelope, event="machine", seq=2, data=sample["machine"])
                    frames = b"".join((json.dumps(obj) + "\n").encode() for obj in [first, event, machine])
                    observer.sendall(frames[:101])
                    observer.sendall(frames[101:])
                    wait_for(ours, lambda s: any("VRAM" in line for line in s["runnerGroups"])
                             and any("84%" in line for line in s["runnerGroups"]), "live readings missing")
                    removed = dict(envelope, event="removed", seq=3,
                                   data=dict(object="telemetry", id=event["data"]["instance_id"]))
                    observer.sendall((json.dumps(removed) + "\n").encode())
                    wait_for(ours, lambda s: "No local servers to monitor." in s["runnerGroups"],
                             "a missing server stayed on screen")
                    hands.click(place(ours, "allTab", "All missing"))
                    if watch_file.read(1) != b"":
                        failed("leaving the tab did not end the live watch")
                send_strip(event="role", seq=7, data=roles)
                expect_strip(scope="Primary · Small")
                strip.close()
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
        server = subprocess.Popen([xvfb, "-displayfd", str(write_end), "-screen", "0", "1600x1000x24", "-nolisten", "tcp"],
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
        port = os.environ.get("DOJO_CHECK_PORT", "7794")
        without_the_program(dojo, env, display, folder, port)
        with_a_stand_in(dojo, env, display, folder, hands, port)
        with_a_link(dojo, env, display, folder, hands, port)
        starting(dojo, env, display, folder, hands, port)
        managing(dojo, env, display, folder, hands, port)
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
