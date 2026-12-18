#!/usr/bin/env python3
"""The Ubuntu window does what a real click and a real key ask of it, in both of its forms.

Runs the real window in a private X server on a small plan, sends it pointer and key events through
the server's test extension, and reads what the window made of them from the window's own state
file (BOCKA_TEST_STATE, with BOCKA_TEST_WHERE=1 for where its row, its field and its buttons are).
No picture is compared. It does this twice:

  the plan's own window (xyntetik-bocka), and
  the plan as one part of another app's window (bocka-part-host, a stand-in for such an app).

In each: a click on a row opens its item; Edit opens the editor and what is typed lands in it;
Cancel closes it; the search field takes keys; Ctrl+N, a key of the plan's, opens its dialog and
Escape closes it. In the other app's window also: what is typed into the app's own field goes there
and the plan takes none of it, a key of the plan's does nothing while the app's page is up, a row
still opens after coming back, and the app's close button is refused while an edit is unsaved and
works once the edit is cancelled.

    window_click_check.py <folder with bocka, xyntetik-bocka and bocka-part-host> [--required]

Never on the screen of whoever runs it: the X server is one this script starts and ends itself
(Xvfb, found on the PATH or named with XVFB=). Without one the check says SKIPPED and why, and ends
with status 0, or with 1 when --required is given. The X server has no window manager, so a window
sits at the screen's corner and a place in the window is the same place on the screen.
"""
import ctypes
import os
import shutil
import subprocess
import sys
import tempfile
import time

# The keys and the state file's reader are the thread check's, beside this file. Nothing is written
# into the source folder for it.
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from window_thread_check import Keys, state  # noqa: E402

NAME = "window click check"
RUNNING = []


def skipped(why, required):
    print("%s: SKIPPED, %s" % (NAME, why))
    sys.exit(1 if required else 0)


def failed(why):
    print("%s: FAILED, %s" % (NAME, why))
    sys.exit(1)


class Hands(Keys):
    """Keys, and the pointer."""

    def __init__(self, display):
        super().__init__(display)
        self.xtst.XTestFakeMotionEvent.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_ulong]
        self.xtst.XTestFakeButtonEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]

    def click(self, place):
        x, y = int(place[0]), int(place[1])
        self.xtst.XTestFakeMotionEvent(self.display, -1, x, y, 0)
        self.x11.XFlush(self.display)
        time.sleep(0.05)
        self.xtst.XTestFakeButtonEvent(self.display, 1, 1, 0)
        self.xtst.XTestFakeButtonEvent(self.display, 1, 0, 0)
        self.x11.XFlush(self.display)
        time.sleep(0.05)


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


def small_plan(cli, folder, env):
    plan = os.path.join(folder, "plan")

    def run(*words, **more):
        done = subprocess.run([cli] + list(words), env=dict(env, **more), capture_output=True, text=True)
        if done.returncode != 0:
            failed("bocka %s: %s" % (" ".join(words[:3]), (done.stderr or done.stdout).strip()))

    run("init", plan, "--name", "Clicked")
    run("project", "new", "A", "Ordinary", "--as", "test", BOCKA_STORE=plan)
    for n in range(1, 6):
        run("new", "--parent", "A", "--title", "Ordinary item %d" % n, "--as", "test", BOCKA_STORE=plan)
    first = os.path.join(plan, "items", "A", "A1.md")
    with open(first) as f:
        text = f.read()
    for n in range(6, 401):
        with open(os.path.join(plan, "items", "A", "A%d.md" % n), "w") as f:
            f.write(text.replace("id: A1\n", "id: A%d\n" % n).replace("Ordinary item 1", "Ordinary item %d" % n))
    return plan


def end(process):
    if process is not None and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()


def the_plans_part(hands, path, form):
    """What both forms must do. Leaves the plan as it found it, with no item's editor open."""
    def where(name, said):
        return wait_for(path, lambda s: name in s["where"], said)["where"][name]

    opened = wait_for(path, lambda s: s["readsTaken"] >= 1 and s["items"] >= 5, "%s did not open the plan" % form)
    if opened["selected"]:
        failed("%s opened with an item already chosen: %s" % (form, opened["selected"]))

    hands.click(where("row", "%s shows no row of the plan" % form))
    chosen = wait_for(path, lambda s: s["selected"] != "", "a click on a row opened no item in %s" % form)

    hands.click(where("edit", "the open item in %s has no Edit button" % form))
    wait_for(path, lambda s: s["editing"] and s.get("focusText") == chosen["title"],
             "a click on Edit did not open the editor with the keys in the title field, in %s" % form)
    hands.type("zq")
    wait_for(path, lambda s: s.get("focusText") == "zq", "what was typed did not land in the editor's field, in %s" % form)
    hands.click(where("cancel", "the editor in %s has no Cancel button" % form))
    wait_for(path, lambda s: not s["editing"], "a click on Cancel did not close the editor, in %s" % form)
    after = state(path)
    if after["title"] != chosen["title"]:
        failed("a cancelled edit changed the item's title, in %s: %r" % (form, after["title"]))

    hands.click(where("search", "%s shows no search field" % form))
    hands.type("ordinary")
    wait_for(path, lambda s: s["query"] == "ordinary", "the search field did not take the keys, in %s" % form)
    for _ in range(len("ordinary")):
        hands.press("BackSpace")
    wait_for(path, lambda s: s["query"] == "", "the search field did not take BackSpace, in %s" % form)

    # A key of the plan's: Ctrl+N asks for a new item in a dialog of its own, Escape leaves it.
    hands.click(where("row", "%s shows no row after the search was emptied" % form))
    wait_for(path, lambda s: s["selected"] != "", "a click on a row opened no item after the search, in %s" % form)
    hands.press("n", held="Control_L")
    wait_for(path, lambda s: s["windows"] == 2 and s["dialogHasTheKeys"], "Ctrl+N did not open the plan's dialog, in %s" % form)
    hands.press("Escape")
    wait_for(path, lambda s: s["windows"] == 1, "Escape did not close the plan's dialog, in %s" % form)
    return chosen


def own_window(programs, plan, env, display, folder):
    path = os.path.join(folder, "own.json")
    shown = subprocess.Popen([os.path.join(programs, "xyntetik-bocka"), "--store", plan],
                             env=dict(env, DISPLAY=display, BOCKA_TEST_STATE=path), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    RUNNING[:] = [shown]
    try:
        hands = Hands(display)
        the_plans_part(hands, path, "the plan's own window")
        hands.press("k", "Control_L")
        hands.type("a400")
        hands.press("Return")
        def visible(s):
            point = s["where"].get("currentRow")
            return s["selected"] == "A400" and point and 0 < point[1] < 800
        before = wait_for(path, visible, "the jump did not bring the distant row into view")
        hands.press("F5")
        wait_for(path, lambda s: s["readsTaken"] > before["readsTaken"] and visible(s), "the row scrolled away on reload")
        print("%s: the plan's own window: a row opens by a click, Edit opens the editor and typing lands in it, "
              "Cancel closes it, the search field takes keys, Ctrl+N and Escape open and close the plan's dialog" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


def as_a_part(programs, plan, env, display, folder):
    path, host_path = os.path.join(folder, "part.json"), os.path.join(folder, "host.json")
    shown = subprocess.Popen([os.path.join(programs, "bocka-part-host"), plan],
                             env=dict(env, DISPLAY=display, BOCKA_TEST_STATE=path, HOST_STATE=host_path),
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    RUNNING[:] = [shown]
    try:
        hands = Hands(display)
        form = "another app's window"

        def host(name, said):
            return wait_for(host_path, lambda s: name in s["where"], said)["where"][name]

        the_plans_part(hands, path, form)

        # The app's own page: its field takes what is typed, and the plan takes none of it.
        hands.click(host("otherTab", "the stand-in app shows no tab of its own"))
        wait_for(host_path, lambda s: s["shown"] == "other", "the app's own tab did not show its page")
        hands.click(host("field", "the stand-in app shows no field of its own"))
        hands.type("hello")
        wait_for(host_path, lambda s: s["fieldText"] == "hello", "what was typed into the app's own field did not land there")
        hands.press("n", held="Control_L")
        time.sleep(0.6)
        now = state(path)
        if now["windows"] != 1 or now["query"] != "":
            failed("the plan took keys meant for the app's own page: %s" % now)

        # Back to the plan: a row opens by a click. (Once every such click was dead in this form.)
        hands.click(host("planTab", "the stand-in app shows no tab for the plan"))
        wait_for(host_path, lambda s: s["shown"] == "plan", "the plan's tab did not show the plan")
        before = state(path)["selected"]
        hands.click(wait_for(path, lambda s: "secondRow" in s["where"], "the plan shows no second row")["where"]["secondRow"])
        wait_for(path, lambda s: s["selected"] not in ("", before), "a click on another row opened no item after coming back to the plan")

        # The app asks the plan before it closes: refused while an edit is not saved.
        hands.click(wait_for(path, lambda s: "edit" in s["where"], "the open item has no Edit button")["where"]["edit"])
        wait_for(path, lambda s: s["editing"], "a click on Edit did not open the editor")
        hands.type("zq")
        wait_for(host_path, lambda s: s["unsaved"] != "", "the plan did not tell the app of its unsaved edit")
        hands.click(host("close", "the app's window has no close button"))
        wait_for(host_path, lambda s: s["refusedToClose"] == 1, "the app closed, or never asked, with an edit unsaved in the plan")
        if shown.poll() is not None:
            failed("the app's window closed with an edit unsaved in the plan")
        hands.click(wait_for(path, lambda s: "cancel" in s["where"], "the editor has no Cancel button")["where"]["cancel"])
        wait_for(host_path, lambda s: s["unsaved"] == "", "the plan still reports an unsaved edit after Cancel")
        RUNNING[:] = []
        hands.click(host("close", "the app's window has no close button"))
        try:
            status = shown.wait(timeout=10)
        except subprocess.TimeoutExpired:
            failed("the app's window did not close once nothing was unsaved")
        if status != 0:
            failed("the app ended with status %d when its window was closed" % status)
        print("%s: as a part of another app's window: the same; the app's own field takes what is typed and the plan none "
              "of it; a row opens after coming back; the close button is refused while an edit is unsaved and closes the "
              "window after Cancel" % NAME)
    finally:
        RUNNING[:] = []
        end(shown)


def main():
    arguments = [a for a in sys.argv[1:] if a != "--required"]
    required = "--required" in sys.argv[1:]
    if len(arguments) != 1:
        print(__doc__)
        sys.exit(2)
    programs = os.path.abspath(arguments[0])
    for program, what in (("bocka", "the command line program"), ("xyntetik-bocka", "the Ubuntu window"),
                          ("bocka-part-host", "the stand-in for another app")):
        if not os.access(os.path.join(programs, program), os.X_OK):
            skipped("%s (%s) is not built here" % (what, program), required)
    xvfb = os.environ.get("XVFB") or shutil.which("Xvfb")
    if not xvfb or not os.access(xvfb, os.X_OK):
        skipped("there is no private X server here (Xvfb on the PATH, or named with XVFB=)", required)

    folder = tempfile.mkdtemp(prefix="bocka-click-check-")
    server = None
    try:
        env = {"PATH": "/usr/bin:/bin", "HOME": folder, "BOCKA_CONFIG_DIR": os.path.join(folder, "config"),
               "BOCKA_CACHE_DIR": os.path.join(folder, "cache"), "BOCKA_LOCK_DIR": os.path.join(folder, "locks")}
        plan = small_plan(os.path.join(programs, "bocka"), folder, env)

        read_end, write_end = os.pipe()
        server = subprocess.Popen([xvfb, "-displayfd", str(write_end), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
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
        # The simple input method: one that asks a service for each key hands letters over late.
        env = dict(env, GDK_BACKEND="x11", GSK_RENDERER="cairo", GTK_IM_MODULE="gtk-im-context-simple", BOCKA_TEST_WHERE="1")
        try:
            Hands(display)
        except OSError as error:
            skipped("real clicks and keys cannot be sent here: %s" % error, required)

        own_window(programs, plan, env, display, folder)
        as_a_part(programs, plan, env, display, folder)
        print("%s: ok" % NAME)
    finally:
        end(server)
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    main()
