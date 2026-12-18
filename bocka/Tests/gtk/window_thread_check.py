#!/usr/bin/env python3
"""The window's thread is not held for as long as the plan is large.

Runs the real Ubuntu window in a private X server on a plan of some four thousand items, lets it
open the plan and read it again, and reads from the window's own state file (BOCKA_TEST_STATE) the
longest time its loop's thread was held meanwhile: a tick every five milliseconds on that loop, and
the longest gap between two. Reading a plan of that size takes a seventh of a second or more; done
on the window's thread it shows here as a gap of that length. Then it makes a change from the window
with real keys (Ctrl+N, a title, Return), which reads the plan under its lock before it writes.

    window_thread_check.py <folder with bocka and xyntetik-bocka> [--required]

Never on the screen of whoever runs it: the X server is one this script starts and ends itself
(Xvfb, found on the PATH or named with XVFB=). Without one the check says SKIPPED and why, and ends
with status 0, or with 1 when --required is given, for a run that must not pass without it.

For repeated reloads and edits, the smallest of three measurements counts: a thread that is really held is held
every time, and a machine that was busy for a moment is not.
"""
import ctypes
import ctypes.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

BOUND_MS = 50
ITEMS = 4000


def skipped(why, required):
    print("window thread check: SKIPPED, %s" % why)
    sys.exit(1 if required else 0)


def failed(why):
    print("window thread check: FAILED, %s" % why)
    sys.exit(1)


def bocka(program, env, *words):
    done = subprocess.run([program] + list(words), env=env, capture_output=True, text=True)
    if done.returncode != 0:
        failed("bocka %s: %s" % (" ".join(words[:3]), (done.stderr or done.stdout).strip()))
    return done.stdout


def large_plan(program, folder, env):
    """An ordinary project that the window shows first, and a second one with thousands of items."""
    plan = os.path.join(folder, "plan")
    bocka(program, env, "init", plan, "--name", "Large")
    env = dict(env, BOCKA_STORE=plan)
    bocka(program, env, "project", "new", "A", "Ordinary", "--as", "test")
    for n in range(1, 21):
        bocka(program, env, "new", "--parent", "A", "--title", "Ordinary item %d" % n, "--as", "test")
    bocka(program, env, "project", "new", "K", "Bulk", "--as", "test")
    bocka(program, env, "new", "--parent", "K", "--title", "Small item 1", "--as", "test")
    first = os.path.join(plan, "items", "K", "K1.md")
    text = open(first).read()
    if "id: K1\n" not in text or "title: Small item 1\n" not in text:
        failed("an item file does not read as this check expects:\n" + text)
    for n in range(2, ITEMS + 1):
        with open(os.path.join(plan, "items", "K", "K%d.md" % n), "w") as f:
            f.write(text.replace("id: K1\n", "id: K%d\n" % n).replace("title: Small item 1\n", "title: Small item %d\n" % n))
    listed = json.loads(bocka(program, env, "list", "--project", "K", "--json"))
    count = len(listed if isinstance(listed, list) else listed.get("items", []))
    if count < ITEMS:
        failed("the large plan holds %d items of %d" % (count, ITEMS))
    return plan


class Keys:
    """Real key events for the private X server, through its test extension."""

    def __init__(self, display):
        x11, xtst = ctypes.util.find_library("X11"), ctypes.util.find_library("Xtst")
        if not x11 or not xtst:
            raise OSError("libX11 or libXtst is not here")
        self.x11, self.xtst = ctypes.CDLL(x11), ctypes.CDLL(xtst)
        self.x11.XOpenDisplay.restype = ctypes.c_void_p
        self.x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
        self.x11.XStringToKeysym.restype = ctypes.c_ulong
        self.x11.XStringToKeysym.argtypes = [ctypes.c_char_p]
        self.x11.XKeysymToKeycode.restype = ctypes.c_ubyte
        self.x11.XKeysymToKeycode.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        self.x11.XFlush.argtypes = [ctypes.c_void_p]
        self.xtst.XTestFakeKeyEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]
        self.display = self.x11.XOpenDisplay(display.encode())
        if not self.display:
            raise OSError("the private X server did not take a second client")

    def code(self, name):
        return self.x11.XKeysymToKeycode(self.display, self.x11.XStringToKeysym(name.encode()))

    def press(self, name, held=None):
        if held:
            self.xtst.XTestFakeKeyEvent(self.display, self.code(held), 1, 0)
        self.xtst.XTestFakeKeyEvent(self.display, self.code(name), 1, 0)
        self.xtst.XTestFakeKeyEvent(self.display, self.code(name), 0, 0)
        if held:
            self.xtst.XTestFakeKeyEvent(self.display, self.code(held), 0, 0)
        self.x11.XFlush(self.display)
        time.sleep(0.03)

    def type(self, text):
        for letter in text:
            self.press("space" if letter == " " else letter)


STAND_IN = """#!/usr/bin/env python3
# Stands in for ssh in the window check: the plan's host is this machine. Every request is passed to
# `bocka remote` and its answer handed back a third of a second later, as a host a network away would.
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
    time.sleep(0.3)
    sys.stdout.buffer.write(answer)
    sys.stdout.buffer.flush()
"""


def on_another_machine(cli, window, folder, env, display, keys):
    """A plan on another machine: what is asked for while a change is on its way is not taken, and the
    window says so after the host's answer and keeps saying it."""
    plan = os.path.join(folder, "host-plan")
    bocka(cli, env, "init", plan, "--name", "On a host")
    there = dict(env, BOCKA_STORE=plan)
    bocka(cli, there, "project", "new", "S", "Small", "--as", "test")
    for n in range(1, 4):
        bocka(cli, there, "new", "--parent", "S", "--title", "Item %d" % n, "--as", "test")
    stand_in = os.path.join(folder, "ssh-stand-in")
    with open(stand_in, "w") as f:
        f.write(STAND_IN)
    os.chmod(stand_in, 0o755)
    path = os.path.join(folder, "state-host.json")
    shown = subprocess.Popen([window, "--store", "ssh://tester@host.example.org" + plan],
                             env=dict(env, DISPLAY=display, GDK_BACKEND="x11", GSK_RENDERER="cairo", BOCKA_TEST_STATE=path,
                                      GTK_IM_MODULE="gtk-im-context-simple", BOCKA_SSH=stand_in, CHECK_BOCKA=cli,
                                      CHECK_HOST_HOME=os.path.join(folder, "host-home"),
                                      BOCKA_CACHE_DIR=os.path.join(folder, "cache-host")),
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    WINDOW[:] = [shown]
    try:
        before = wait_for(path, lambda s: s["readsTaken"] >= 1 and s["items"] >= 3 and not s["line"],
                          "the window did not open the plan on the stand-in host", seconds=60)
        title = "sent to the host"
        keys.press("n", held="Control_L")
        wait_for(path, lambda s: s["dialogHasTheKeys"], "the dialog for a new item did not take the keys after Ctrl+N")
        keys.type(title)
        wait_for(path, lambda s: s["dialogText"] == title, "the dialog's field did not hold the typed title", seconds=5)
        keys.press("Return")
        # while the new item is on its way to the host: asked for, and not to be taken
        keys.press("z", held="Control_L")
        wait_for(path, lambda s: s["ownChanges"] > before["ownChanges"] and not s["changeUnderWay"],
                 "the change sent to the stand-in host did not come back")
        time.sleep(1.0)
        after = state(path) or {}
        if after.get("items") != before["items"] + 1:
            failed("a new item and then Ctrl+Z while it was on its way: %s items before, %s after; the item was to stay"
                   % (before["items"], after.get("items")))
        said = after.get("message", "")
        if "was not taken" not in said or "host.example.org" not in said:
            failed("what was asked for while a change was on its way to the host was not taken, and the window's "
                   "foot does not say so after the answer: %r" % said)
        print("window thread check: on a plan on another machine the same was refused, and after the host's answer the foot says: %s" % said)
    finally:
        if shown.poll() is None:
            shown.terminate()
            try:
                shown.wait(timeout=5)
            except subprocess.TimeoutExpired:
                shown.kill()


def state(path):
    try:
        return json.load(open(path))
    except (OSError, ValueError):
        return None


WINDOW = []


def wait_for(path, what, said, seconds=30):
    until = time.time() + seconds
    while time.time() < until:
        now = state(path)
        if now is not None and what(now):
            return now
        # A window that has ended leaves its last state behind: said at once, as what it is.
        if WINDOW and WINDOW[0].poll() is not None:
            failed("the window ended by itself, with status %d, while the check waited: %s; its last state: %s"
                   % (WINDOW[0].returncode, said, now))
        time.sleep(0.05)
    failed("%s within %d s; the window's state: %s" % (said, seconds, state(path)))


def new_measure(path):
    """Takes the state file away, so that the window starts its measure over, and waits for the new one."""
    os.remove(path)
    return wait_for(path, lambda s: True, "the window did not write its state again")


def main():
    arguments = [a for a in sys.argv[1:] if a != "--required"]
    required = "--required" in sys.argv[1:]
    if len(arguments) != 1:
        print(__doc__)
        sys.exit(2)
    programs = os.path.abspath(arguments[0])
    cli, window = os.path.join(programs, "bocka"), os.path.join(programs, "xyntetik-bocka")
    for program, what in ((cli, "the command line program (bocka)"), (window, "the Ubuntu window (xyntetik-bocka)")):
        if not os.access(program, os.X_OK):
            skipped("%s is not built here" % what, required)
    xvfb = os.environ.get("XVFB") or shutil.which("Xvfb")
    if not xvfb or not os.access(xvfb, os.X_OK):
        skipped("there is no private X server here (Xvfb on the PATH, or named with XVFB=)", required)

    folder = tempfile.mkdtemp(prefix="bocka-window-check-")
    server = shown = None
    try:
        env = {"PATH": "/usr/bin:/bin", "HOME": folder, "BOCKA_CONFIG_DIR": os.path.join(folder, "config"),
               "BOCKA_CACHE_DIR": os.path.join(folder, "cache"), "BOCKA_LOCK_DIR": os.path.join(folder, "locks")}
        plan = large_plan(cli, folder, env)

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

        path = os.path.join(folder, "state.json")
        display = ":" + number.decode().strip()
        shown = subprocess.Popen([window, "--store", plan],
                                 # The simple input method: one that asks a service for each key (the desktop's
                                 # usual one) hands letters over late, and Return can overtake a typed title.
                                 env=dict(env, DISPLAY=display, GDK_BACKEND="x11", GSK_RENDERER="cairo", BOCKA_TEST_STATE=path,
                                          GTK_IM_MODULE="gtk-im-context-simple"),
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        WINDOW.append(shown)

        # The open: from the loop's first turn to the plan on the screen.
        opened = wait_for(path, lambda s: s["readsTaken"] >= 1 and s["items"] >= ITEMS, "the window did not open the plan")
        time.sleep(0.5)
        opened = state(path) or opened
        open_ms = opened["longestGapMs"]

        # The reload: someone else changes a file of the plan, three times; the smallest counts.
        reloads = []
        target = os.path.join(plan, "items", "K", "K%d.md" % ITEMS)
        for turn in range(3):
            before = new_measure(path)
            text = open(target).read()
            with open(target, "w") as f:
                f.write(text.rstrip("\n") + "\n\nA line by another hand, %d.\n" % turn)
            wait_for(path, lambda s: s["readsTaken"] > before["readsTaken"], "the window did not read the plan again")
            time.sleep(0.3)
            reloads.append((state(path) or {}).get("longestGapMs", 1e9))
        reload_ms = min(reloads)

        # A change from the window, by real keys: a new item, three times; the smallest counts.
        try:
            keys = Keys(display)
        except OSError as why:
            keys = None
            print("window thread check: the change from the window was SKIPPED, %s" % why)
            if required:
                sys.exit(1)
        changes = []
        for turn in range(3 if keys else 0):
            before = new_measure(path)
            title = "from the keyboard %d" % turn
            # The title is typed when the window says its dialog has the keys, not after a pause that a
            # busy machine outlasts: typed too early, the letters go to the window behind the dialog.
            keys.press("n", held="Control_L")
            wait_for(path, lambda s: s["dialogHasTheKeys"], "the dialog for a new item did not take the keys after Ctrl+N")
            keys.type(title)
            # Return goes when the field holds the title, not on the hope that it does.
            wait_for(path, lambda s: s["dialogText"] == title, "the dialog's field did not hold the typed title", seconds=5)
            keys.press("Return")
            wait_for(path, lambda s: s["ownChanges"] > before["ownChanges"] and s["title"] == title,
                     "the window did not make the change asked for by Ctrl+N, a title and Return")
            time.sleep(0.3)
            changes.append((state(path) or {}).get("longestGapMs", 1e9))
        change_ms = min(changes) if changes else 0

        # A held Ctrl+Z: three presses in a row, each while the one before is still being written, take
        # back three changes. Undo and redo are taken in order on a plan on this machine; none is refused.
        undo_ms = 0
        if keys:
            before = new_measure(path)
            for _ in range(3):
                keys.press("z", held="Control_L")
            wait_for(path, lambda s: s["ownChanges"] >= before["ownChanges"] + 3 and not s["changeUnderWay"],
                     "three Ctrl+Z in a row did not take three changes back")
            time.sleep(0.5)
            after = state(path) or {}
            if after.get("items") != before["items"] - 3 or after.get("ownChanges") != before["ownChanges"] + 3:
                failed("three Ctrl+Z in a row took back %s changes, counted %s; three were to be taken, in order"
                       % (before["items"] - after.get("items", 0), after.get("ownChanges", 0) - before["ownChanges"]))
            if "was not taken" in after.get("message", ""):
                failed("a held Ctrl+Z met the refusal: %r" % after.get("message"))
            undo_ms = after.get("longestGapMs", 1e9)
            print("window thread check: three Ctrl+Z in a row took back three changes, none refused")

        # Everything else is still refused while a change is written, and said: a new item, then Alt+Up
        # twice in a row. The first moves the item up one place; the second is not taken.
        if keys:
            before = state(path)
            title = "to be moved"
            keys.press("n", held="Control_L")
            wait_for(path, lambda s: s["dialogHasTheKeys"], "the dialog for a new item did not take the keys after Ctrl+N")
            keys.type(title)
            wait_for(path, lambda s: s["dialogText"] == title, "the dialog's field did not hold the typed title", seconds=5)
            keys.press("Return")
            made = wait_for(path, lambda s: s["ownChanges"] > before["ownChanges"] and s["title"] == title and not s["changeUnderWay"],
                            "the window did not make the new item to be moved")
            time.sleep(0.3)
            keys.press("Up", held="Alt_L")
            keys.press("Up", held="Alt_L")
            wait_for(path, lambda s: s["ownChanges"] > made["ownChanges"] and not s["changeUnderWay"], "Alt+Up did not move the item")
            time.sleep(1.0)
            after = state(path) or {}
            if after.get("ownChanges") != made["ownChanges"] + 1:
                failed("Alt+Up twice in a row made %s changes; one was to be made and the other refused"
                       % (after.get("ownChanges", 0) - made["ownChanges"]))
            if "was not taken" not in after.get("message", ""):
                failed("the second Alt+Up was not taken and the window did not say so; its foot: %r" % after.get("message"))
            print("window thread check: a second change of another kind asked for while one was written was refused, and the foot says: %s"
                  % after["message"])

        if keys:
            # Jump to a distant item so the large project itself has to be drawn.
            keys.press("k", "Control_L")
            keys.type("k%d" % ITEMS)
            time.sleep(0.3)
            new_measure(path)
            keys.press("Return")
            wait_for(path, lambda s: s["selected"] == "K%d" % ITEMS, "the jump to the large project failed")
            time.sleep(0.5)
            project_ms = state(path)["longestGapMs"]
            print("window thread check: %d ms to show the project of %d items" % (project_ms, ITEMS))
            if project_ms > BOUND_MS:
                failed("showing the large project held the window longer than %d ms" % BOUND_MS)

        print("window thread check: a plan of %d items; the window's thread was held at most %d ms as it opened it, "
              "%d ms as it read it again (of %s)%s; the bound is %d ms"
              % (opened["items"], open_ms, reload_ms, ", ".join("%d" % r for r in reloads),
                 ", %d ms as it made a change (of %s) and %d ms as it took three back in a row"
                 % (change_ms, ", ".join("%d" % c for c in changes), undo_ms) if changes else "",
                 BOUND_MS))
        if open_ms > BOUND_MS or reload_ms > BOUND_MS or change_ms > BOUND_MS or undo_ms > BOUND_MS:
            failed("the window's thread was held longer than %d ms" % BOUND_MS)
        if keys:
            shown.terminate()
            shown.wait(timeout=10)
            on_another_machine(cli, window, folder, env, display, keys)
        print("window thread check: ok")
    finally:
        for process in (shown, server):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    main()
