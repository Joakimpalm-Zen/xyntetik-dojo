#!/usr/bin/env python3
"""Dojo's Ubuntu window with the plan's tab does what real clicks and keys ask of it.

Runs the real window in a private X server in its driven mode (DOJO_SMOKE=1 DOJO_SMOKE_DRIVEN=1: a
state folder of its own, shell panes that wait for a line, no routine), with a small plan in its
tab, sends pointer and key events through the server's test extension, and reads what came of them
from two state files: the window's own (DOJO_TEST_STATE) and the plan's (BOCKA_TEST_STATE). No
picture is compared.

  Six shells keep their keys through resize, zoom, focus, theme and view changes. Then with one shell:
  Alt+B shows the plan; a click on a row of it opens the item (the plan has the keys).
  Edit and two letters leave an edit unsaved. Alt+1 turns to the panes.
  The window's close button, with that edit unsaved AND a session running: the window stays, turns
  to the plan and says why, and does not ask about the session, since nothing is ending.
  Cancel in the plan: the line that said why is gone.
  The close button again, the session still running: now the question about it is asked. Escape
  answers no: the window stays and the session runs on.
  Alt+1, a click into the pane, a line typed: the pane has it and answers, and the plan took none.
  The pane's program has ended with its answer. The close button now closes the window, unasked,
  and the app ends with status 0.

Then once more with the plan on another machine, a stand-in host that can be made silent:

  A new item is sent from the plan's tab and the host does not answer: the plan waits.
  Meanwhile Alt+1 turns to the panes, and a line typed into the pane reaches its program, which
  answers. The plan is still waiting then.
  The host answers: the plan has its new item.

    window_plan_check.py <xyntetik-dojo> <bocka, the command line program> [--required]

Never on the screen of whoever runs it: the X server is one this script starts and ends itself
(Xvfb, found on the PATH or named with XVFB=). Without one it says SKIPPED and ends with status 0,
or 1 with --required. The keys and the pointer are the plan's own check's, in bocka/Tests/gtk.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "bocka", "Tests", "gtk"))
from window_size import resize  # noqa: E402
from window_click_check import Hands, end, small_plan, state  # noqa: E402

NAME = "window plan check"
STAND_IN = """#!/usr/bin/env python3
# Stands in for ssh: the plan's host is this machine. Every request goes to `bocka remote`; its answer
# is kept back for as long as the file CHECK_HOLD names is there: a host that has gone silent.
import os, subprocess, sys, time
home = os.environ["CHECK_HOST_HOME"]
host = subprocess.Popen([os.environ["CHECK_BOCKA"], "remote"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        env={"PATH": "/usr/bin:/bin", "HOME": home, "BOCKA_CONFIG_DIR": home + "/config",
                             "BOCKA_LOCK_DIR": home + "/locks"})
while True:
    line = sys.stdin.buffer.readline()
    if not line:
        break
    host.stdin.write(line)
    host.stdin.flush()
    answer = host.stdout.readline()
    while os.path.exists(os.environ["CHECK_HOLD"]):
        time.sleep(0.05)
    sys.stdout.buffer.write(answer)
    sys.stdout.buffer.flush()
"""
UNSAVED = "An edit in the plan is not saved"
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


def start(dojo, env, display, plan, ours, plans, more=None):
    # Drive the actual window process. A wrapper terminated during cleanup can
    # leave its private bus and desktop services holding file watches.
    shown = subprocess.Popen([dojo], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             env=dict(env, DISPLAY=display, GDK_BACKEND="x11", GSK_RENDERER="cairo",
                                      DBUS_SESSION_BUS_ADDRESS="disabled:", GTK_A11Y="none", GIO_USE_VFS="local",
                                      GTK_IM_MODULE="gtk-im-context-simple", DOJO_SMOKE="1", DOJO_SMOKE_DRIVEN="1",
                                      DOJO_SMOKE_PLAN=plan, DOJO_PORT=os.environ.get("DOJO_CHECK_PORT", "7793"),
                                      DOJO_TEST_STATE=ours, BOCKA_TEST_STATE=plans, BOCKA_TEST_WHERE="1", **(more or {})))
    RUNNING[:] = [shown]
    return shown


def place(path, name, said):
    return wait_for(path, lambda s: name in s["where"], said)["where"][name]


def close_unasked(hands, shown, ours):
    """The pane's program has ended and nothing is unsaved: the close button closes the window."""
    wait_for(ours, lambda s: s["live"] == 0, "the pane's program did not end after its answer")
    RUNNING[:] = []
    hands.click(place(ours, "close", "the window has no close button"))
    try:
        status = shown.wait(timeout=15)
    except subprocess.TimeoutExpired:
        failed("the window did not close with nothing unsaved and no session running; its state: %s" % state(ours))
    if status != 0:
        failed("the app ended with status %d when its window was closed" % status)


def resize_grid(dojo, env, display, plan, folder, hands):
    """Keep an unfinished line through resizing, zoom, focus, a theme change and a trip into Bocka."""
    ours, plans = os.path.join(folder, "grid.json"), os.path.join(folder, "grid-plan.json")
    shown = start(dojo, env, display, plan, ours, plans, dict(DOJO_TEST_GRID="1", G_DEBUG="fatal-criticals"))
    try:
        wait_for(ours, lambda s: s["live"] == 6 and s["started"] == 6 and "pane" in s["where"], "the six shells did not start")
        hands.click(place(ours, "pane", "no first terminal"))
        hands.type("before")
        wait_for(ours, lambda s: "before" in s["paneText"], "the first pane did not take the draft")
        for width, height in [(1280, 720), (960, 540), (800, 600), (640, 480), (1500, 950)]:
            resize(hands, width, height)
            wait_for(ours, lambda s: width - 60 < s["where"]["close"][0] < width and s["live"] == 6
                     and width / 2 > s["where"]["focusPane"][0], "grid did not fit %dx%d" % (width, height), seconds=4)
        hands.press("7", held="Alt_L")
        place(ours, "visibleTab", "the last tab was not in view")
        resize(hands, 700, 520)
        wait_for(ours, lambda s: s["where"]["close"][0] < 700 and "visibleTab" in s["where"],
                 "shrinking hid the active tab", seconds=3)
        hands.press("1", held="Alt_L")
        wait_for(ours, lambda s: "focusPane" in s["where"] and "visibleTab" in s["where"],
                 "returning to the grid left All out of view", seconds=3)
        hands.click(place(ours, "focusPane", "cannot focus the first shell"))
        place(ours, "restoreGrid", "the terminal did not expand")
        hands.press("equal", held="Control_L")
        for width in range(1500, 619, -40):
            resize(hands, width, 520)
            time.sleep(0.02)
        wait_for(ours, lambda s: 520 < s["where"]["restoreGrid"][0] < 630, "the focused pane did not shrink")
        hands.click(place(ours, "appearance", "no theme menu"))
        hands.click(place(ours, "themeDark", "no dark theme"))
        wait_for(ours, lambda s: s["dark"] and "themeDark" not in s["where"], "the dark theme did not take")
        hands.click(place(ours, "restoreGrid", "lost the restore button"))
        resize(hands, 1280, 720)
        wait_for(ours, lambda s: s["where"]["close"][0] > 1200 and "focusPane" in s["where"], "no restored grid")
        hands.press("0", held="Control_L")
        hands.click(place(ours, "planTab", "no plan tab"))
        wait_for(ours, lambda s: s["shown"] == "plan", "the plan did not open")
        hands.press("2", held="Alt_L")
        wait_for(ours, lambda s: "restoreGrid" in s["where"] and s["live"] == 6, "lost a shell on the way back")
        hands.type("after")
        hands.press("Return")
        wait_for(ours, lambda s: "ok beforeafter" in s["paneText"] and s["live"] == 5,
                 "resizing lost input or changed the target terminal")
        for i in range(3, 8):
            hands.press(str(i), held="Alt_L")
            hands.press("Return")
            wait_for(ours, lambda s: s["live"] == 7 - i, "the next terminal did not receive Return")
        close_unasked(hands, shown, ours)
        print("%s: six shells kept their keys through resizing, zoom, focus, theme and view changes" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


def on_this_machine(dojo, cli, env, display, plan, folder, hands):
    ours, plans = os.path.join(folder, "dojo.json"), os.path.join(folder, "plan.json")
    shown = start(dojo, env, display, plan, ours, plans)
    try:
        wait_for(ours, lambda s: s["panes"] == 1 and s["live"] == 1 and s["shown"] == "panes" and "pane" in s["where"],
                 "the window did not come up with its one running pane shown")
        wait_for(plans, lambda s: s["readsTaken"] >= 1 and s["items"] >= 5, "the plan in the window's tab was not opened")

        # Theme and navigation live outside the terminal. Changing either keeps its session.
        where = state(ours)["where"]
        if "appearance" not in where or "panesTab" not in where:
            failed("the rail has no appearance menu or Panes button")
        if not (where["panesTab"][1] < where["planTab"][1] < where["appearance"][1]):
            failed("the appearance menu belongs below Panes and Bocka")
        hands.click(place(ours, "focusPane", "the pane has no expand button"))
        place(ours, "restoreGrid", "the expanded pane has no restore button")
        system = state(ours)["dark"]
        for name, dark in (("themeDark", True), ("themeLight", False), ("themeSystem", system)):
            hands.click(place(ours, "appearance", "the theme menu is missing"))
            hands.click(place(ours, name, "no " + name + " choice"))
            wait_for(ours, lambda s: name not in s["where"] and s["dark"] == dark and s["live"] == 1,
                     "the theme did not change with the terminal still running: " + name)
        hands.click(place(ours, "restoreGrid", "the theme change lost the focused pane"))
        place(ours, "focusPane", "the header did not restore the grid")
        hands.click(place(ours, "planTab", "the plan is missing"))
        wait_for(ours, lambda s: s["shown"] == "plan", "the Bocka rail button did not open the plan")
        hands.click(place(ours, "panesTab", "the Panes button is missing"))
        wait_for(ours, lambda s: s["shown"] == "panes" and s["live"] == 1, "the terminal was lost")
        # Alt+B, by a real key: the plan is shown and has the keys.
        hands.click(place(ours, "pane", "the pane is not on the screen"))
        hands.press("b", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "plan", "Alt+B did not show the plan")
        resize(hands, 800, 600)
        wait_for(ours, lambda s: s["where"]["close"][0] < 800, "the plan did not shrink")
        hands.click(place(plans, "row", "the plan shows no row"))
        chosen = wait_for(plans, lambda s: s["selected"] != "", "a click on a row of the plan opened no item")

        # An edit that is not saved, and a session that runs: the close button.
        wait_for(plans, lambda s: 0 < s["where"]["edit"][0] < 780,
                 "the selected item's Edit button was cut off at 800 pixels", seconds=4)
        hands.click(place(plans, "edit", "the open item has no Edit button"))
        wait_for(plans, lambda s: s["editing"] and s.get("focusText") == chosen["title"], "Edit did not open the editor with the keys")
        hands.type("zq")
        wait_for(ours, lambda s: s["unsavedInThePlan"] != "", "the plan did not tell the window of its unsaved edit")
        resize(hands, 1500, 950)
        wait_for(ours, lambda s: s["where"]["close"][0] > 1400 and s["unsavedInThePlan"],
                 "the unsaved plan edit did not survive restoring the window")
        hands.press("1", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "panes", "Alt+1 did not turn to the panes")
        hands.click(place(ours, "close", "the window has no close button"))
        refused = wait_for(ours, lambda s: s["shown"] == "plan" and UNSAVED in s["problem"],
                           "the close button, with an edit unsaved in the plan, did not turn to the plan and say why")
        time.sleep(0.5)
        refused = state(ours)
        if shown.poll() is not None:
            failed("the window closed with an edit unsaved in the plan")
        if refused["windows"] != 1:
            failed("with an edit unsaved the window also asked about the running session: %s" % refused)
        if refused["live"] != 1:
            failed("the refused close ended the session: %s" % refused)

        hands.click(place(plans, "cancel", "the editor has no Cancel button"))
        wait_for(ours, lambda s: s["unsavedInThePlan"] == "" and UNSAVED not in s["problem"],
                 "after Cancel the window still says an edit is unsaved")

        # A question added by a worker while the plan is open appears in Needs you.
        # Check the result through the command that wrote it, using the same scratch plan.
        def command(*words):
            return subprocess.check_output([cli, *words], text=True,
                                           env=dict(env, BOCKA_STORE=plan))

        command("set", "A2", "--as", "test", "owner_decision=Which version?", "owner_options=Use the draft :: Ready now | Wait")
        hands.press("3", held="Control_L")
        hands.click(place(plans, "answer", "Needs you did not show the new question"))
        wait_for(plans, lambda s: "answer" not in s["where"], "the answered question was still offered")
        answer = command("show", "A2")
        if "Owner's answer" not in answer or "Use the draft (asked: Which version?)" not in answer:
            failed("the command did not see the answer from the plan tab")
        print("%s: the plan showed a new question and the command read back the answer" % NAME)

        # Nothing unsaved now, the session still running: the question about it.
        hands.click(place(ours, "close", "the window has no close button"))
        wait_for(ours, lambda s: s["windows"] == 2, "the close button did not ask about the running session")
        hands.press("Escape")
        stayed = wait_for(ours, lambda s: s["windows"] == 1, "Escape did not answer the question")
        if shown.poll() is not None or stayed["live"] != 1:
            failed("after a no to the question the window or its session was gone: %s" % stayed)

        # A pane keeps its keys: what is typed into it lands there, and the plan takes none.
        hands.press("1", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "panes", "Alt+1 did not turn to the panes")
        before = state(plans)
        hands.click(place(ours, "pane", "the pane is not on the screen"))
        hands.type("hello")
        hands.press("Return")
        wait_for(ours, lambda s: "ok hello" in s["paneText"], "what was typed into the pane did not reach its program")
        after = state(plans)
        if (after["query"], after["selected"], after["editing"], after["windows"]) != (before["query"], before["selected"], before["editing"], before["windows"]):
            failed("the plan took keys that were typed into a pane: before %s, after %s" % (before, after))

        # With the last pane closed (zero panes open), Alt+B, Alt+1 and Ctrl+PageDown/PageUp still move
        # between the plan and All, and keys pressed on the empty All view do not reach the hidden plan.
        wait_for(ours, lambda s: s["live"] == 0, "the pane's program did not end after its answer")
        hands.click(place(ours, "paneClose", "the pane has no close button"))
        wait_for(ours, lambda s: s["panes"] == 0 and s["shown"] == "panes", "closing the last pane did not leave the empty window")
        hands.press("b", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "plan", "Alt+B did not show the plan with no panes open")
        hands.press("1", held="Control_L")
        hands.click(place(plans, "row", "Ready showed no row"))
        wait_for(plans, lambda s: s["selected"] != "", "a click on a row opened no item with no panes open")
        hands.press("1", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "panes", "Alt+1 did not leave the plan with no panes open", seconds=3)
        # The previous selection can still be in the plan's last snapshot when
        # the click returns. Take the baseline once the plan itself is hidden.
        before_empty = wait_for(plans, lambda s: not s["where"] and s["selected"] != "",
                                "the plan still showed controls after switching to All")
        hands.press("n", held="Control_L")
        hands.type("d")
        time.sleep(0.3)
        after_empty = state(plans)
        if (after_empty["ownChanges"], after_empty["selected"], after_empty["editing"], after_empty["windows"], after_empty["query"]) != (
                before_empty["ownChanges"], before_empty["selected"], before_empty["editing"], before_empty["windows"], before_empty["query"]):
            failed("the hidden plan took keys on the empty All view: before %s, after %s" % (before_empty, after_empty))
        hands.press("Page_Down", held="Control_L")
        wait_for(ours, lambda s: s["shown"] == "plan", "Ctrl+PageDown did not step to the plan with no panes open", seconds=3)
        hands.press("Page_Up", held="Control_L")
        wait_for(ours, lambda s: s["shown"] == "panes", "Ctrl+PageUp did not step from the plan to All with no panes open", seconds=3)

        close_unasked(hands, shown, ours)
        print("%s: Alt+B shows the plan and a row opens; the close button with an edit unsaved and a session running is "
              "refused for the edit alone and says why; after Cancel it asks about the session, and Escape keeps both; "
              "a line typed into a pane reaches the pane and not the plan; with nothing left the window closes" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


def on_a_silent_host(dojo, cli, env, display, folder, hands):
    """The plan on another machine, whose host goes silent while a change is on its way."""
    plan = os.path.join(folder, "host-plan")

    def bocka(*words, **more):
        done = subprocess.run([cli] + list(words), env=dict(env, **more), capture_output=True, text=True)
        if done.returncode != 0:
            failed("bocka %s: %s" % (" ".join(words[:3]), (done.stderr or done.stdout).strip()))

    bocka("init", plan, "--name", "On a host")
    bocka("project", "new", "S", "Small", "--as", "test", BOCKA_STORE=plan)
    for n in range(1, 4):
        bocka("new", "--parent", "S", "--title", "Item %d" % n, "--as", "test", BOCKA_STORE=plan)
    stand_in, hold = os.path.join(folder, "ssh-stand-in"), os.path.join(folder, "host-is-silent")
    with open(stand_in, "w") as f:
        f.write(STAND_IN)
    os.chmod(stand_in, 0o755)
    ours, plans = os.path.join(folder, "dojo-host.json"), os.path.join(folder, "plan-host.json")
    shown = start(dojo, env, display, "ssh://tester@host.example.org" + plan, ours, plans,
                  {"BOCKA_SSH": stand_in, "CHECK_BOCKA": cli, "CHECK_HOST_HOME": os.path.join(folder, "host-home"),
                   "CHECK_HOLD": hold, "BOCKA_CACHE_DIR": os.path.join(folder, "cache-host")})
    try:
        wait_for(ours, lambda s: s["panes"] == 1 and s["live"] == 1 and "pane" in s["where"],
                 "the window did not come up with its one running pane shown")
        before = wait_for(plans, lambda s: s["readsTaken"] >= 1 and s["items"] >= 3 and not s["line"],
                          "the plan on the stand-in host was not opened in the window's tab", seconds=60)
        hands.click(place(ours, "pane", "the pane is not on the screen"))
        hands.press("b", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "plan", "Alt+B did not show the plan")
        hands.click(place(plans, "row", "the plan shows no row"))
        wait_for(plans, lambda s: s["selected"] != "", "a click on a row of the plan opened no item")

        # The host goes silent, and a new item is sent to it: the plan waits.
        open(hold, "w").close()
        title = "sent while silent"
        hands.press("n", held="Control_L")
        wait_for(plans, lambda s: s["dialogHasTheKeys"], "the dialog for a new item did not take the keys after Ctrl+N")
        hands.type(title)
        wait_for(plans, lambda s: s["dialogText"] == title, "the dialog's field did not hold the typed title", seconds=5)
        hands.press("Return")
        wait_for(plans, lambda s: s["changeUnderWay"], "the plan did not start to wait for its host")

        # Meanwhile the window is Dojo's: its key turns to the panes, and a pane's program gets a line.
        hands.press("1", held="Alt_L")
        wait_for(ours, lambda s: s["shown"] == "panes", "Alt+1 did not turn to the panes while the plan waited for its host")
        hands.click(place(ours, "pane", "the pane is not on the screen"))
        hands.type("hello")
        hands.press("Return")
        wait_for(ours, lambda s: "ok hello" in s["paneText"],
                 "what was typed into a pane did not reach its program while the plan waited for its host")
        still = state(plans)
        if not still["changeUnderWay"] or still["items"] != before["items"]:
            failed("the plan was no longer waiting when the pane had its line, so nothing was shown: %s" % still)

        # The host answers.
        os.remove(hold)
        wait_for(plans, lambda s: not s["changeUnderWay"] and s["items"] == before["items"] + 1,
                 "the plan did not get its new item when the host answered again", seconds=30)
        close_unasked(hands, shown, ours)
        print("%s: with the plan on a host that went silent while a new item was on its way: Alt+1 turned to the panes "
              "and a line typed into a pane reached its program, the plan still waiting; the host answered and the "
              "plan has the item" % NAME)
    finally:
        RUNNING[:] = []
        if os.path.exists(hold):
            os.remove(hold)
        end(shown)


def main():
    arguments = [a for a in sys.argv[1:] if a != "--required"]
    required = "--required" in sys.argv[1:]
    if len(arguments) != 2:
        print(__doc__)
        sys.exit(2)
    dojo, cli = os.path.abspath(arguments[0]), os.path.abspath(arguments[1])
    for program, what in ((dojo, "Dojo's Ubuntu window"), (cli, "the plan's command line program")):
        if not os.access(program, os.X_OK):
            skipped("%s is not built here (%s)" % (what, program), required)
    xvfb = os.environ.get("XVFB") or shutil.which("Xvfb")
    if not xvfb or not os.access(xvfb, os.X_OK):
        skipped("there is no private X server here (Xvfb on the PATH, or named with XVFB=)", required)

    folder = tempfile.mkdtemp(prefix="dojo-plan-check-")
    server = None
    try:
        env = {"PATH": "/usr/bin:/bin", "HOME": folder, "TMPDIR": folder, "BOCKA_CONFIG_DIR": os.path.join(folder, "config"),
               "BOCKA_CACHE_DIR": os.path.join(folder, "cache"), "BOCKA_LOCK_DIR": os.path.join(folder, "locks")}
        plan = small_plan(cli, folder, env)

        read_end, write_end = os.pipe()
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
        resize_grid(dojo, env, display, plan, folder, hands)
        on_this_machine(dojo, cli, env, display, plan, folder, hands)
        on_a_silent_host(dojo, cli, env, display, folder, hands)
        print("%s: ok" % NAME)
    finally:
        end(server)
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    main()
