#!/usr/bin/env python3
"""Checks the files a release publishes for Ubuntu, as they were built.

    release-check.py <folder with the package, the archive and SHA256SUMS> [--required]

It reads THOSE files and nothing from the tree: the sums, then the archive and the package each
unpacked into a scratch folder of its own. Nothing is installed on the machine that runs it.

  The sums        both files are named in SHA256SUMS and have those sums; nothing else is in the folder.
  The archive     one folder with the expected files and links and no other; VERSION says the version;
                  bocka, deshi and dojo-runner need only the C library, the maths library, the compiler's support
                  libraries and the loader (a new entry is a failure: it would be a package a plain
                  machine lacks); bocka, deshi, dojo-runner and dojo each say the version; bocka makes a plan, adds
                  an item, claims it and closes it; deshi answers one prompt from a stand-in model
                  server; dojo prints its usage, and with no Dojo says which way there is none:
                  outside a pane that it is not inside Dojo, and with a pane's token and nothing
                  listening that the bus is not reachable; status 1 and nothing else said, both times.
  The package     its fields (name, version, python3 among what it needs, that it takes the earlier
                  plan package's place); no script of its own and no file outside /usr, so removing it
                  cannot touch anything a user wrote; every command of the archive from its /usr/bin,
                  the two windows' programs, launchers whose program and icon are in the package; no
                  program in it needs a Swift or Rust library; its copyright file carries the notices.
                  With a private X server (Xvfb on the PATH, or XVFB=): the app's own launch proof run
                  from the unpacked package, and the plan's window opening a plan. Without one that
                  part says SKIPPED, or fails with --required.

What this cannot show, and a hosted job in clean containers has to: that `apt install ./file` succeeds
on a machine with none of the build's packages, that the commands run there, and that `apt remove`
leaves a user's files as they were.
"""
import hashlib
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

NAME = "release check"
# What the compiled commands may need from the machine. A name that is not here is a new thing to install.
ALLOWED = {"libc.so.6", "libm.so.6", "libgcc_s.so.1", "libstdc++.so.6", "ld-linux-x86-64.so.2", "ld-linux-aarch64.so.1"}



def failed(why):
    print("%s: FAILED, %s" % (NAME, why))
    sys.exit(1)


def said(what):
    print("%s: %s" % (NAME, what))


def run(words, env, **more):
    return subprocess.run(words, env=env, capture_output=True, text=True, timeout=120, **more)


def needed(path):
    """The libraries a program asks the loader for, or None when the file is no program of that kind."""
    done = subprocess.run(["objdump", "-p", path], capture_output=True, text=True)
    if done.returncode != 0:
        return None
    return [line.split()[1] for line in done.stdout.splitlines() if line.strip().startswith("NEEDED")]


def sums(folder):
    listed = {}
    path = os.path.join(folder, "SHA256SUMS")
    if not os.path.isfile(path):
        failed("%s has no SHA256SUMS" % folder)
    for line in open(path):
        match = re.fullmatch(r"([0-9a-f]{64})  (\S+)\n", line)
        if not match:
            failed("a line of SHA256SUMS is not of the form sha256sum -c reads: %r" % line)
        listed[match.group(2)] = match.group(1)
    there = sorted(name for name in os.listdir(folder) if name != "SHA256SUMS")
    if there != sorted(listed):
        failed("SHA256SUMS names %s and the folder holds %s" % (sorted(listed), there))
    for name, want in listed.items():
        digest = hashlib.sha256()
        with open(os.path.join(folder, name), "rb") as f:
            for block in iter(lambda: f.read(1 << 20), b""):
                digest.update(block)
        if digest.hexdigest() != want:
            failed("%s does not have the sum SHA256SUMS gives it" % name)
    debs = [n for n in listed if re.fullmatch(r"xyntetik-dojo_[a-z0-9]+\.deb", n)]
    archives = [n for n in listed if re.fullmatch(r"xyntetik-dojo-cli_linux_[a-z0-9_]+\.tar\.gz", n)]
    if len(debs) != 1 or len(archives) != 1 or len(listed) != 2:
        failed("a release has one package and one archive, by their published names; found %s" % sorted(listed))
    said("the sums: %s and %s are as SHA256SUMS says, and nothing else is in the folder" % (debs[0], archives[0]))
    return os.path.join(folder, debs[0]), os.path.join(folder, archives[0])


class Stand(http.server.BaseHTTPRequestHandler):
    """A few lines that stand in for a model server: one model, and every chat answered with one word."""
    chats = []

    def log_message(self, *arguments):
        pass

    def answer(self, kind, body):
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.startswith("/v1/models"):
            self.answer("application/json", json.dumps({"data": [{"id": "test", "context_window": 32768, "max_tokens": 4096}]}))
        else:
            self.answer("application/json", "{}")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path.startswith("/v1/chat/completions"):
            Stand.chats.append(body)
            reply = {"choices": [{"delta": {"content": "Done."}, "finish_reason": "stop"}]}
            self.answer("text/event-stream", "data: " + json.dumps(reply) + "\n\ndata: [DONE]\n\n")
        else:
            self.answer("application/json", "{}")


def passive_controller(dojo, env, where):
    done = run([dojo, "runner", "status", "--if-running", "--json"], env)
    expected = {"id": None, "ok": True, "result": {"supervisor": None}, "schema": "dojo.runner.v1"}
    if done.returncode or done.stderr or json.loads(done.stdout) != expected:
        failed("the controller did not report an idle home in %s" % where)
    if os.path.lexists(os.path.join(env["HOME"], ".dojo")):
        failed("looking at Runner status created state in %s" % where)


def commands(bin_folder, version, scratch, where):
    """What every command must do, from `bin_folder`. Returns the plan it made."""
    home = os.path.join(scratch, "home-" + where)
    os.makedirs(home)
    env = {"PATH": "/usr/bin:/bin", "HOME": home, "TMPDIR": home, "BOCKA_CONFIG_DIR": os.path.join(home, "config"),
           "BOCKA_CACHE_DIR": os.path.join(home, "cache"), "BOCKA_LOCK_DIR": os.path.join(home, "locks")}

    def command(name):
        path = os.path.join(bin_folder, name)
        if not os.access(path, os.X_OK):
            failed("%s has no command %s that can be run" % (where, name))
        return path

    passive_controller(command("dojo"), env, where)
    for name in ("bocka", "deshi", "dojo-runner"):
        libraries = needed(os.path.realpath(command(name)))
        if libraries is None:
            failed("%s in %s is not a program objdump can read" % (name, where))
        new = sorted(set(libraries) - ALLOWED)
        if new:
            failed("%s in %s needs %s, which a plain machine may lack; the allowed list is %s" % (name, where, new, sorted(ALLOWED)))
    for name in ("bocka", "deshi", "dojo", "dojo-runner"):
        done = run([command(name), "--version"], env)
        if done.returncode != 0 or done.stdout.strip() != "%s %s" % (name, version):
            failed("%s --version in %s said %r with status %d; expected %r" % (name, where, done.stdout.strip(), done.returncode, "%s %s" % (name, version)))
    if os.path.realpath(command("bocka-relay")) != os.path.realpath(command("bocka")):
        failed("bocka-relay in %s is not bocka under its other name" % where)

    plan = os.path.join(home, "plan")
    steps = [(["init", plan, "--name", "Checked"], {}), (["project", "new", "A", "First", "--as", "check"], {"BOCKA_STORE": plan}),
             (["new", "--parent", "A", "--title", "One thing", "--as", "check"], {"BOCKA_STORE": plan}),
             (["claim", "A1", "--as", "check"], {"BOCKA_STORE": plan}),
             (["set", "A1", "status=done", "evidence=commit:abc1234", "--as", "check"], {"BOCKA_STORE": plan})]
    for words, more in steps:
        done = run([command("bocka")] + words, dict(env, **more))
        if done.returncode != 0:
            failed("bocka %s in %s: %s" % (" ".join(words[:2]), where, (done.stderr or done.stdout).strip()))
    shown = run([command("bocka"), "show", "A1"], dict(env, BOCKA_STORE=plan))
    if "status: done" not in shown.stdout:
        failed("the item bocka made, claimed and closed in %s does not read as done:\n%s" % (where, shown.stdout))

    Stand.chats = []
    server = http.server.HTTPServer(("127.0.0.1", 0), Stand)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        done = run([command("deshi"), "--url", "http://127.0.0.1:%d/v1" % server.server_port, "--model", "test", "--no-session",
                    "-p", "Say done."], env, cwd=home)
    finally:
        server.shutdown()
    if done.returncode != 0 or len(Stand.chats) != 1 or "Done." not in done.stdout:
        failed("deshi in %s, asked one thing of the stand-in server: status %d, %d chats reached the server, it said %r %r"
               % (where, done.returncode, len(Stand.chats), done.stdout[-200:], done.stderr[-200:]))

    alone = run([command("dojo")], env)
    if alone.returncode != 2 or "usage: dojo" not in alone.stderr:
        failed("dojo with no words in %s: status %d, %r" % (where, alone.returncode, alone.stderr[:120]))
    # With no Dojo there are two ways to be without one, and the command says which. `env` holds no
    # token, so the first is a shell that is no pane: nothing is asked of any port. The second is a
    # pane's token with nothing listening: keep a private port bound without listening until the command exits.
    outside = run([command("dojo"), "panes"], env)
    if (outside.returncode, outside.stdout, outside.stderr) != (1, "", "dojo: not inside Xyntetik Dojo: DOJO_TOKEN is not set\n"):
        failed("dojo panes outside a pane, in %s: status %d, said %r %r"
               % (where, outside.returncode, outside.stdout[:160], outside.stderr[:160]))
    with socket.socket() as taken:
        taken.bind(("127.0.0.1", 0))
        port = taken.getsockname()[1]
        nobody = run([command("dojo"), "panes"], dict(env, DOJO_TOKEN="check", DOJO_PANE="check", DOJO_PORT=str(port)))
    if (nobody.returncode, nobody.stdout) != (1, "") or not nobody.stderr.startswith("dojo: bus not reachable on 127.0.0.1:%d: " % port):
        failed("dojo panes with a pane's token and no Dojo running, in %s: status %d, said %r %r"
               % (where, nobody.returncode, nobody.stdout[:160], nobody.stderr[:160]))
    return plan


def archive(path, scratch):
    out = os.path.join(scratch, "archive")
    with tarfile.open(path) as tar:
        members = tar.getmembers()
        tops = {m.name.split("/")[0] for m in members}
        if len(tops) != 1 or not re.fullmatch(r"xyntetik-dojo-cli-\d+\.\d+\.\d+", next(iter(tops))):
            failed("the archive is not one folder named xyntetik-dojo-cli-<version>: %s" % sorted(tops))
        top = next(iter(tops))
        for m in members:
            if m.name.startswith("/") or ".." in m.name.split("/") or (m.uid, m.gid) != (0, 0):
                failed("the archive's entry %s has a path or an owner it must not have" % m.name)
            if not (m.isfile() or m.isdir() or m.issym()):
                failed("the archive's entry %s is not a file, a folder or a link" % m.name)
        want = {"", "VERSION", "bin", "bin/bocka", "bin/bocka-relay", "bin/deshi", "bin/dojo", "bin/dojo-runner", "lib", "lib/dojo",
                "lib/dojo/dojo-mcp.py", "lib/dojo/dojo-pi.ts", "lib/dojo/runner-start.sh", "share", "share/doc",
                "share/doc/LICENSE", "share/doc/README.md", "share/doc/THIRD-PARTY-NOTICES"}
        have = {m.name[len(top):].lstrip("/") for m in members}
        if have != want:
            failed("the archive holds %s too many and lacks %s" % (sorted(have - want), sorted(want - have)))
        links = {m.name[len(top) + 1:]: m.linkname for m in members if m.issym()}
        if links != {"bin/dojo": "../lib/dojo/dojo-mcp.py", "bin/bocka-relay": "bocka"}:
            failed("the archive's links are %s" % links)
        tar.extractall(out, filter="data")
    version = top[len("xyntetik-dojo-cli-"):]
    if open(os.path.join(out, top, "VERSION")).read() != version + "\n":
        failed("the archive's VERSION file does not say %s" % version)
    commands(os.path.join(out, top, "bin"), version, scratch, "the archive")
    said("the archive: one folder for version %s with its seventeen entries and no other; bocka, deshi and dojo-runner need only %s; "
         "bocka, deshi and dojo say the version; bocka made a plan, an item, claimed and closed it; deshi answered a prompt "
         "from a stand-in server; dojo printed its usage, said outside a pane that it is not inside Dojo, and with a pane's "
         "token and nothing listening that the bus is not reachable" % (version, ", ".join(sorted(ALLOWED - {"ld-linux-aarch64.so.1"}))))
    return version


def package(path, version, scratch, required):
    fields = {}
    for name in ("Package", "Version", "Depends", "Recommends", "Conflicts", "Replaces"):
        fields[name] = subprocess.run(["dpkg-deb", "--field", path, name], capture_output=True, text=True).stdout.strip()
    if fields["Package"] != "xyntetik-dojo" or fields["Version"] != version:
        failed("the package says it is %s %s; the archive is version %s" % (fields["Package"], fields["Version"], version))
    if "python3" not in [word.strip().split(" ")[0] for word in fields["Depends"].split(",")]:
        failed("the package does not ask for python3, which the dojo command needs: %s" % fields["Depends"])
    if "ripgrep" not in [word.strip().split(" ")[0] for word in fields["Recommends"].split(",")]:
        failed("the package no longer recommends ripgrep for the worker's rg searches")
    if fields["Conflicts"] != "xyntetik-bocka" or fields["Replaces"] != "xyntetik-bocka":
        failed("the package does not take the earlier plan package's place, which owns /usr/bin/bocka: Conflicts %r, Replaces %r"
               % (fields["Conflicts"], fields["Replaces"]))
    control = os.path.join(scratch, "control")
    subprocess.run(["dpkg-deb", "-e", path, control], check=True)
    scripts = sorted(set(os.listdir(control)) - {"control", "md5sums"})
    if scripts:
        failed("the package runs something of its own when installed or removed: %s" % scripts)
    root = os.path.join(scratch, "root")
    subprocess.run(["dpkg-deb", "-x", path, root], check=True)
    if sorted(os.listdir(root)) != ["usr"]:
        failed("the package puts files outside /usr: %s" % sorted(os.listdir(root)))

    for dirpath, _, names in os.walk(root):
        for name in names:
            full = os.path.join(dirpath, name)
            if os.path.islink(full):
                if not os.path.realpath(full).startswith(root + os.sep):
                    failed("the package's link %s leads out of the package" % full[len(root):])
                continue
            libraries = needed(full) if open(full, "rb").read(4) == b"\x7fELF" else None
            for library in libraries or []:
                if re.search(r"swift|Foundation|libstd-|rustc", library):
                    failed("%s needs %s: the machine would need Swift or Rust" % (full[len(root):], library))
    commands(os.path.join(root, "usr/bin"), version, scratch, "the package")
    for name in ("xyntetik-dojo", "xyntetik-bocka"):
        if not os.access(os.path.join(root, "usr/bin", name), os.X_OK):
            failed("the package has no program %s that can be run" % name)
    names = {}
    for launcher in ("com.xyntetik.dojo", "com.xyntetik.bocka"):
        text = open(os.path.join(root, "usr/share/applications", launcher + ".desktop")).read()
        entry = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
        if not os.access(root + entry["Exec"], os.X_OK):
            failed("the launcher %s starts %s, which is not in the package" % (launcher, entry["Exec"]))
        if not os.path.isfile(os.path.join(root, "usr/share/icons/hicolor/scalable/apps", entry["Icon"] + ".svg")):
            failed("the launcher %s has no icon in the package" % launcher)
        names[launcher] = entry["Name"]
    if names["com.xyntetik.dojo"] != "Dojo":
        failed("the desktop launcher must say Dojo")
    notices = open(os.path.join(root, "usr/share/doc/xyntetik-dojo/copyright")).read()
    for word in ("SwiftTerm", "swift-crypto", "reqwest", "Rust standard library", "Apache"):
        if word not in notices:
            failed("the package's copyright file does not carry the notice for %s" % word)
    said("the package: xyntetik-dojo %s, needs python3, takes the earlier plan package's place; no script of its own and no file "
         "outside /usr; the same commands from its /usr/bin pass the same checks; launchers named %r and %r start programs and "
         "show icons that are in it; no program in it needs a Swift or Rust library; its copyright file carries the notices"
         % (version, names["com.xyntetik.dojo"], names["com.xyntetik.bocka"]))
    windows(root, scratch, required)


def windows(root, scratch, required):
    xvfb = os.environ.get("XVFB") or shutil.which("Xvfb")
    if not xvfb or not os.access(xvfb, os.X_OK):
        if required:
            failed("there is no private X server here (Xvfb on the PATH, or named with XVFB=), and the windows were required")
        said("the windows: SKIPPED, there is no private X server here (Xvfb on the PATH, or named with XVFB=)")
        return
    read_end, write_end = os.pipe()
    server = subprocess.Popen([xvfb, "-displayfd", str(write_end), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
                              pass_fds=[write_end], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.close(write_end)
    number = b""
    until = time.time() + 20
    while not number.endswith(b"\n") and time.time() < until and server.poll() is None:
        number += os.read(read_end, 16)
    os.close(read_end)
    shown = None
    try:
        if not number.strip().isdigit():
            failed("the private X server did not start (%s)" % xvfb)
        home = os.path.join(scratch, "home-windows")
        os.makedirs(home)
        env = {"PATH": "/usr/bin:/bin", "HOME": home, "TMPDIR": home, "DISPLAY": ":" + number.decode().strip(),
               "GDK_BACKEND": "x11", "GSK_RENDERER": "cairo", "BOCKA_CONFIG_DIR": os.path.join(home, "config"),
               "BOCKA_CACHE_DIR": os.path.join(home, "cache"), "BOCKA_LOCK_DIR": os.path.join(home, "locks")}
        words = [os.path.join(root, "usr/lib/xyntetik-dojo/xyntetik-dojo")]
        if shutil.which("dbus-run-session"):
            words = ["dbus-run-session", "--"] + words
        smoke = subprocess.run(words, env=dict(env, DOJO_SMOKE="1", DOJO_PORT=os.environ.get("DOJO_CHECK_PORT", "7794")),
                               capture_output=True, text=True, timeout=180)
        if smoke.returncode != 0 or "DOJO_SMOKE ok" not in smoke.stdout:
            failed("the app's launch proof from the unpacked package: status %d, %s" % (smoke.returncode, smoke.stdout.strip()[-300:]))

        plan = os.path.join(scratch, "home-the package", "plan")
        state = os.path.join(home, "plan-window.json")
        shown = subprocess.Popen([os.path.join(root, "usr/lib/xyntetik-bocka/xyntetik-bocka"), "--store", plan],
                                 env=dict(env, BOCKA_TEST_STATE=state), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        until, opened = time.time() + 30, None
        while time.time() < until and shown.poll() is None:
            try:
                opened = json.load(open(state))
                if opened["readsTaken"] >= 1 and opened["plan"] == "Checked" and opened["items"] >= 2:
                    break
            except (OSError, ValueError, KeyError):
                pass
            time.sleep(0.1)
        else:
            failed("the plan's window from the unpacked package did not open the plan; its state: %s" % opened)
        said("the windows, in a private X server: the app's own launch proof passed from the unpacked package, and the plan's "
             "window opened the plan that the package's bocka had made")
    finally:
        for process in (shown, server):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()


def main():
    arguments = [a for a in sys.argv[1:] if a != "--required"]
    if len(arguments) != 1 or not os.path.isdir(arguments[0]):
        print(__doc__)
        sys.exit(2)
    for tool in ("objdump", "dpkg-deb"):
        if not shutil.which(tool):
            failed("%s is needed to read the files and is not here" % tool)
    deb, tarball = sums(os.path.abspath(arguments[0]))
    scratch = tempfile.mkdtemp(prefix="release-check-")
    try:
        version = archive(tarball, scratch)
        package(deb, version, scratch, "--required" in sys.argv[1:])
        said("not shown here, and left to clean containers: that apt installs the package on a machine with none of the "
             "build's packages, and that removing it leaves a user's files as they were")
        said("ok")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    main()
