#!/usr/bin/env python3
"""The mechanical half of AGENTS.md, for the hygiene workflow and `make test`.

    check-hygiene.py --files                       # the tracked tree: prose and personal details
    check-hygiene.py --range BASE..HEAD [--text FILE ...]   # commit messages and pull request text
    check-hygiene.py --self-test

Commits: a Co-Authored-By trailer, when present, is exactly `Co-Authored-By: <Agent> (<Model>) &
Joakimpalm-Zen` and there is one; no Claude-Session line, no e-mail address, no session URL or id, no
em dash. Tree: no em dash in Markdown, Dojo Sources or Swift and Rust comments. Quoted output in
tests and model prompts can contain punctuation. No home paths, personal addresses, private network
addresses, machine names or user names anywhere.
"""
import hashlib
import re
import subprocess
import sys

OWNER = "Joakimpalm-Zen"
TRAILER = re.compile(r"^Co-Authored-By: [^()\n]+ \([^()\n]+\) & " + re.escape(OWNER) + r"$")
EMAIL = re.compile(r"[\w.+-]+@[\w-]+\.[\w.-]+")
SESSION = re.compile(r"claude\.ai/\S*|/session/|Claude-Session:|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", re.I)
EM_DASH = "—"
# Nothing personal: home paths with a user name, private network addresses, the owner's own addresses,
# and machine or user names that belong to the owner's desk, not to this program.
PERSONAL = [
    (re.compile(r"/Users/(?!me\b)[A-Za-z]"), "a home path with a user name"),
    (re.compile(r"/c/Users/(?!me\b)[A-Za-z]"), "a Windows home path with a user name"),
    (re.compile(r"\b(?:192\.168|10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}\b"), "a private network address"),
    (re.compile(r"@(?:hotmail|gmail|outlook|icloud)\.", re.I), "a personal e-mail address"),
    (re.compile(r"\b(?:zenzombie|zen@|mainbox|blackwell|galaxa\d*|strata|zen-gaming|windows3070)\b", re.I),
     "a machine or user name"),
    # where a private plan is kept: a folder a cloud client syncs, or a host's work folder
    (re.compile(r"Library/(?:CloudStorage|Mobile Documents)/"), "a path into a synced folder"),
    (re.compile(r"(?<![\w.])~/origin\b"), "a host's work folder"),
    (re.compile(r"\bDawn-\d\b"), "an agent session name"),
    (re.compile(r"C:[\\/]+projectgrid", re.I), "the Windows host's work path"),
    (re.compile(r"\bexec-share/"), "the lab's shared work directory"),
    (re.compile(r"(?<![\w/])/home/(?!me\b|tester\b)[A-Za-z]"), "a Linux home path with a user name"),
    (re.compile(r"[A-Z]:\\Users\\(?!me\b)[A-Za-z]"), "a Windows home path with a user name"),
    (re.compile(r"\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b"), "a Tailscale address"),
    (re.compile(r"\b(?:fd[0-9a-f]{2}|fe80):[0-9a-f:]+\b", re.I), "a private IPv6 address"),
    (re.compile(r"\b[a-z0-9-]+\.ts\.net\b", re.I), "a host name on the home network"),
    (re.compile(r"\b(?:gh[pousr]|github_pat|hf|sk|xox[abp])_[A-Za-z0-9_-]{10,}"), "an access token"),
    (re.compile(r"://[^/\s:@]+:[^/\s@]+@"), "credentials in a URL"),
    (re.compile(r"(?<![\w.+-])(?!noreply@)[\w.+-]+@(?!users\.noreply\.github\.com\b|noreply\.xyntetik\.com\b)(?![\w.-]*example\.)[\w-]+\.[\w.-]*[A-Za-z]"), "an e-mail address"),
]
# Only the exact artificial value can be exempted, in the named test module
# with the reason on its own line of code. Always scan the rest of the line.
FIXTURES = {
    "deshi/src/helper_model.rs": {"user:pw@example.com": "fake URL userinfo for rejection"},
    "deshi/src/settings.rs": {"user:pw@example.com": "fake URL userinfo for rejection"},
    "deshi/src/memory.rs": {
        "ghp_1234567890abcdefghij123456": "synthetic token for redaction",
        "demo:dummy@example.org": "fake credentials for redaction",
    },
    "deshi/src/web_fetch.rs": {
        "name:secret@example.com": "fake URL userinfo for rejection",
        "10.2.3.4": "private IPv4 rejection",
        "100.64.0.1": "shared address space rejection",
        "fd00::1": "unique local IPv6 rejection",
    },
}


def without_fixture(path, line):
    for value, reason in FIXTURES.get(path, {}).items():
        if line.endswith("// hygiene fixture: " + reason):
            return line.replace(value, "fixture", 1)
    return line


# Test for known private names without listing them in the public tree.
PRIVATE_NAMES = {
    "d61ce927cc46a489744e3c9d3a3b650863710483dca5ed60cceed09bfd2c7ed7",
    "97b6c28b5bc8f06aeca0f9cd9fa4bb0c7372c7562162c31b74df25ca4b46d1a2",
    "4f6328c0af6c1d800d781df95d713dd38694961fbb24b1c943962619927a8aad",
    "ce9c5871ba3e0f2789be86484fc2fd283585cb4324fe7b1ebfad0726171ff4fb",
}


def private_name(line, names=PRIVATE_NAMES):
    return any(hashlib.sha256(word.encode()).hexdigest() in names
               for word in re.findall(r"\b(?:zen|xyntetik)-\w+", line.lower()))


def comment_lines(text):
    """Line numbers of dashes in comments, ignoring quoted output and raw prompts."""
    token = re.compile(r'\x27"\x27|//|/\*|\*/|(?:r?#+)?(?:"""|")|\\.')
    depth = 0
    quote = ""
    for n, line in enumerate(text.splitlines(), 1):
        pos = 0
        while match := token.search(line, pos):
            part = match.group()
            if quote:
                if line.startswith(quote, match.start()):
                    pos = match.start() + len(quote)
                    quote = ""
                    continue
            elif depth:
                if EM_DASH in line[pos:match.start()]:
                    yield n
                depth += (part == "/*") - (part == "*/")
            elif part == "//":
                if EM_DASH in line[match.end():]:
                    yield n
                break
            elif part == "/*":
                depth = 1
            elif part.endswith('"'):
                quote = '"' * part.count('"') + '#' * part.count('#')
            pos = match.end()
        else:
            if depth and EM_DASH in line[pos:]:
                yield n


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def check_message(text, where):
    problems = []
    trailers = [l for l in text.splitlines() if l.startswith("Co-Authored-By:")]
    if len(trailers) > 1:
        problems.append(f"{where}: {len(trailers)} Co-Authored-By trailers, one is the rule")
    for t in trailers:
        if not TRAILER.match(t):
            problems.append(f"{where}: trailer not in the form 'Co-Authored-By: <Agent> (<Model>) & {OWNER}': {t}")
    body = "\n".join(l for l in text.splitlines() if not l.startswith("Co-Authored-By:"))
    if SESSION.search(text):
        problems.append(f"{where}: a session id, session URL or Claude-Session line")
    if EMAIL.search(body):
        problems.append(f"{where}: an e-mail address")
    if EM_DASH in text:
        problems.append(f"{where}: an em dash")
    return problems


def check_range(rng):
    problems = []
    for sha in git("rev-list", "--no-merges", rng).split():
        text = git("log", "-1", "--format=%B", sha)
        problems += check_message(text, sha[:10])
    return problems


def check_files(paths):
    problems = []
    for path in paths:
        # The checker's own patterns and self-test samples are not findings.
        if not path or path == "tools/check-hygiene.py":
            continue
        if path.endswith("/check-hygiene.py"):
            problems.append(f"{path}: duplicate hygiene checker, keep only tools/check-hygiene.py")
            continue
        try:
            text = open(path, encoding="utf-8").read()
        except (UnicodeDecodeError, IsADirectoryError):
            continue
        problems += check_text(path, text)
    return problems


def check_text(path, text):
    problems = []
    # Keep upstream author addresses in the generated distribution file
    # and digest-named license copies. All other checks still apply.
    carried = path == "THIRD-PARTY-NOTICES" or (
        path.startswith("packaging/notices/cargo/") and
        path == "packaging/notices/cargo/" + hashlib.sha256(text.encode()).hexdigest() + ".txt")
    prose = path.endswith(".md") or path.startswith("Sources/")
    comments = set(comment_lines(text)) if path.endswith((".swift", ".rs")) and EM_DASH in text else set()
    in_tests = False
    for n, line in enumerate(text.splitlines(), 1):
        if line == "#[cfg(test)]":
            in_tests = True
        if in_tests:
            line = without_fixture(path, line)
        if EM_DASH in line and (prose or n in comments):
            problems.append(f"{path}:{n}: an em dash")
        if private_name(line):
            problems.append(f"{path}:{n}: a private name")
        for pattern, what in PERSONAL:
            if carried and what in ("a personal e-mail address", "an e-mail address"):
                continue
            if pattern.search(line):
                problems.append(f"{path}:{n}: {what}")
    return problems


def self_test():
    ok = True
    address = "author@acme.com"
    carried = "packaging/notices/cargo/" + hashlib.sha256(address.encode()).hexdigest() + ".txt"
    ok &= not check_text(carried, address)
    ok &= not check_text("THIRD-PARTY-NOTICES", address)
    ok &= bool(check_text("THIRD-PARTY-NOTICES", "/home/someone/work"))
    ok &= bool(check_text(carried, address + " changed"))
    ok &= bool(check_text("packaging/notices/cargo/extra.txt", address))
    ok &= bool(check_text("packaging/notices/cargo.json", address))
    names = {hashlib.sha256(b"xyntetik-sample").hexdigest()}
    ok &= private_name("../Xyntetik-Sample/docs", names)
    ok &= not private_name("xyntetik-samples", names)
    for path in ("bocka/Sources/Plan.swift", "deshi/src/main.rs", "dojo-runner/src/main.rs"):
        for prose in ("// a — b", """let c = '"'; // a — b""", 'work("https://example.org") // a — b', "/* a\n — b */"):
            ok &= len(check_text(path, prose)) == 1 or print("missed comment", path, prose) or False
        for quoted in ('"https://host — text"', '#"// a — b"#', '"""\n// a — b\n"""'):
            ok &= not check_text(path, quoted) or print("quoted", path, quoted) or False
        ok &= bool(check_text(path, '"/home/someone/work"'))
    ok &= len(check_files(["tools/check-hygiene.py", "bocka/tools/check-hygiene.py"])) == 1
    ok &= len(check_text("docs/test.md", "~/Library/CloudStorage/Plan\n~/origin/project")) == 2
    path = "deshi/src/web_fetch.rs"
    marked = '"http://10.2.3.4", // hygiene fixture: private IPv4 rejection'
    test = "#[cfg(test)]\n"
    ok &= not check_text(path, test + marked)
    ok &= bool(check_text(path, marked))
    ok &= bool(check_text(path, test + marked.split(",")[0]))
    ok &= bool(check_text(path, test + "192.168.2.3 " + marked))
    ok &= bool(check_text("deshi/src/other.rs", test + marked))
    good = "A change\n\nCo-Authored-By: Claude Code (Fable 5.1) & Joakimpalm-Zen\n"
    ok &= check_message(good, "good") == []
    ok &= any("form" in p for p in check_message("x\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n", "bad"))
    ok &= any("one is the rule" in p for p in check_message(good + "Co-Authored-By: Codex (gpt) & Joakimpalm-Zen\n", "two"))
    ok &= any("session" in p for p in check_message("x\n\nClaude-Session: 123\n", "session"))
    ok &= any("session" in p for p in check_message("see https://claude.ai/code/session/abc\n", "url"))
    ok &= any("e-mail" in p for p in check_message("mail me at someone@example.com\n", "mail"))
    ok &= any("em dash" in p for p in check_message("a — b\n", "dash"))
    ok &= check_message("plain words, no trailer\n", "plain") == []
    for sample, what in [("galaxa1", "session"), ("windows3070", "session"), ("ZEN-GAMING", "machine"),
                         ("Dawn-1", "session"), ("C:\\projectgrid\\x", "work path"), ("/home/lab/workspace/exec-share/x", "lab"),
                         ("/Users/someone/x", "home"), ("192.168.1.9", "network"), ("a@hotmail.com", "e-mail"), ("ZENZOMBIE", "name"),
                         ("/home/someone/x", "linux home"), ("C:\\Users\\someone\\x", "windows home"), ("100.101.2.3", "tailscale"),
                         ("fd7a:115c:a1e0::1", "ipv6"), ("mybox.ts.net", "tailnet"), ("ghp_abcdefghijklmnop1234", "token"),
                         ("https://user:secret@host/x", "url credentials"), ("someone@acme.com", "any e-mail")]:
        ok &= any(p.search(sample) for p, _ in PERSONAL) or print("missed", what) or False
    ok &= not any(p.search("/Users/me/repo") or p.search('home: "/c/Users/me"') for p, _ in PERSONAL)
    for clean in ["127.0.0.1:7788", "100.1.2.3", "the local network", "/home/me/x", "$tmp/home/heads", "C:\\Users\\me",
                  "noreply@users.noreply.github.com", "antigravity@noreply.xyntetik.com", "user@lab.example.org", "<noreply@anthropic.com>", "pi-2.local"]:
        ok &= not any(p.search(clean) for p, _ in PERSONAL) or print("false alarm", clean) or False
    print("check-hygiene self-test", "ok" if ok else "FAILED")
    return 0 if ok else 1


def main(argv):
    if "--self-test" in argv:
        return self_test()
    problems = []
    if "--files" in argv:
        problems += check_files(git("ls-files", "-z").split("\0"))
    if "--range" in argv:
        problems += check_range(argv[argv.index("--range") + 1])
    for i, a in enumerate(argv):
        if a == "--text":
            problems += check_message(open(argv[i + 1], encoding="utf-8").read(), argv[i + 1])
    for p in problems:
        print(p)
    print("check-hygiene", "ok" if not problems else f"{len(problems)} problem(s)")
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
