#!/usr/bin/env python3
"""Deterministic command policy for Alfred (ALF-43).

classify() returns one of:
  allow   - recognised read-only (or scratch-only) command; run without a shell
  approve - anything else; needs Antonio's button, then runs in bash as shown
  deny    - would expose a secret, or cannot be displayed faithfully

Allowed commands are executed from the argv parsed here, never by a shell, so
what is checked is what runs.
"""

import os
import re
import unicodedata
from typing import List, NamedTuple

SCRATCH = "/tmp/alfred-work"
HOST_ROOTFS = "/data/local/debian"


class Segment(NamedTuple):
    joiner: str          # "", "|", "&&", "||", ";"
    argv: List[str]
    redirects: list      # (fd, path, append) ; path "&1" duplicates stdout


class Verdict(NamedTuple):
    verdict: str
    reason: str
    segments: list


class NeedsShell(Exception):
    pass


def parse(command):
    """Split into segments, refusing anything only a shell could interpret."""
    segments, argv, redirects = [], [], []
    word, joiner, pending = None, "", None
    i, n = 0, len(command)

    def end_word():
        nonlocal word, pending
        if word is None:
            return
        if pending:
            redirects.append((pending[0], word, pending[1]))
            pending = None
        else:
            argv.append(word)
        word = None

    def end_segment(next_joiner):
        nonlocal argv, redirects, joiner
        end_word()
        if not argv or pending:
            raise NeedsShell("sintaxe de shell")
        segments.append(Segment(joiner, argv, redirects))
        argv, redirects, joiner = [], [], next_joiner

    while i < n:
        c = command[i]
        if c in " \t":
            end_word()
        elif c == "'":
            end = command.find("'", i + 1)
            if end < 0:
                raise NeedsShell("aspas abertas")
            word = (word or "") + command[i + 1:end]
            i = end
        elif c == '"':
            i += 1
            word = word or ""
            while i < n and command[i] != '"':
                if command[i] in "$`\\":
                    raise NeedsShell("expansão")
                word += command[i]
                i += 1
            if i >= n:
                raise NeedsShell("aspas abertas")
        elif c in "|&;":
            two = command[i:i + 2]
            if two in ("&&", "||"):
                end_segment(two)
                i += 1
            elif c == "&":
                raise NeedsShell("segundo plano")
            else:
                end_segment(c)
        elif c == ">":
            fd = 1
            if word in ("1", "2"):
                fd, word = int(word), None
            end_word()
            if pending:
                raise NeedsShell("redirecionamento")
            if command[i:i + 3] == ">&1":
                redirects.append((fd, "&1", False))
                i += 2
            else:
                append = command[i:i + 2] == ">>"
                i += 1 if append else 0
                pending = (fd, append)
        elif c in "$`()<\n*?[]{}\\#" or (c == "~" and word is None):
            raise NeedsShell("expansão ou construção de shell")
        else:
            word = (word or "") + c
        i += 1
    end_segment("")
    return segments


# -- secrets -------------------------------------------------------------------

SECRET_NAME = re.compile(
    r"(^\.env)|(\.env($|\.))|\.(pem|key|p12|jks)$|^id_(rsa|ed25519|ecdsa)|credentials|"
    r"^\.(netrc|npmrc|pgpass)$|^(g?shadow)$|^acme\.json$|secrets?($|\.)|\.id_ed25519", re.I)
SECRET_DIRS = ("/root/.config", "/root/.ssh", "/root/.docker", "/root/.gnupg", "/root/.gemini",
               "/root/.claude.json", "/root/.claude-secondary", "/root/.claude-third", "/data/adb",
               "/etc/ssh", "/data/misc/wifi", "/data/misc/apexdata/com.android.wifi", "/data/misc/keystore",
               "/data/data", "/data/user", "/data/system", "/var/lib/docker/containers",
               "/var/lib/docker/volumes", "/dev/block", "/dev/mem", "/proc/kcore")
PROC_PRIVATE = re.compile(r"^/proc/[^/]+(/task/[^/]+)?/(environ|mem|root|fd|cwd|map_files)(/|$)")


def is_secret_path(token, cwd="/root"):
    for part in {token, token.split("=", 1)[-1], token.split(":", 1)[-1]}:
        if not part or part.startswith("-"):
            continue
        raw = os.path.normpath(os.path.join(cwd, part))
        if PROC_PRIVATE.match(raw):
            return True
        for path in {raw, os.path.realpath(raw)}:
            if path.startswith(HOST_ROOTFS + "/"):
                path = path[len(HOST_ROOTFS):]
            if PROC_PRIVATE.match(path) or SECRET_NAME.search(os.path.basename(path)):
                return True
            if any(path == d or path.startswith(d + "/") for d in SECRET_DIRS):
                return True
    return False


REDACTIONS = [
    (re.compile(r"sk-ant-[A-Za-z0-9_\-]{6,}|sk-[A-Za-z0-9_\-]{24,}"), "[REDACTED]"),
    (re.compile(r"xox[abposr]-[A-Za-z0-9\-]{8,}|xapp-[A-Za-z0-9\-]{8,}"), "[REDACTED]"),
    (re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z_\-]{20,}"), "[REDACTED]"),
    (re.compile(r"\b\d{8,10}:[A-Za-z0-9_\-]{30,}"), "[REDACTED]"),
    (re.compile(r"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"), "[REDACTED]"),
    (re.compile(r"(://[^/\s:@]*):[^/\s@]+@"), r"\1:[REDACTED]@"),
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|\Z)", re.S), "[REDACTED]"),
    (re.compile(r"(?i)([A-Z0-9_]*(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD)[A-Z0-9_]*[\"']?\s*[=:]\s*)[\"']?[^\s\"',}]{6,}"),
     r"\1[REDACTED]"),
]


def redact(text, known=()):
    for value in sorted(known, key=len, reverse=True):
        text = text.replace(value, "[REDACTED]")
    for pattern, replacement in REDACTIONS:
        text = pattern.sub(replacement, text)
    return text


# -- allowlist -----------------------------------------------------------------

SYSTEM_BINS = ("/usr/bin", "/bin", "/usr/sbin", "/sbin", "/system/bin")
PLAIN = {"cat", "head", "tail", "wc", "stat", "ls", "df", "du", "free", "uptime", "uname", "id",
         "whoami", "pgrep", "lsblk", "cut", "tr", "echo", "printf", "pwd", "which", "md5sum",
         "sha256sum", "readlink", "realpath", "basename", "dirname", "true", "getprop"}


def _has(args, *prefixes):
    return any(a.startswith(p) for a in args for p in prefixes)


def _short(args, letters):
    return any(a.startswith("-") and not a.startswith("--") and set(a[1:]) & set(letters) for a in args)


def in_scratch(path, cwd="/root"):
    full = os.path.realpath(os.path.join(cwd, path))
    return full.startswith(os.path.realpath(SCRATCH) + "/") or full == os.path.realpath(SCRATCH)


def _ps(args):
    value = False
    for a in args:
        if value:
            value = False
        elif a.startswith("-"):
            value = a[-1] in "oOpuCG" and not a.startswith("--")
        elif "e" in a and not a.isdigit():
            return False  # BSD "e" prints every process environment
    return True


def _docker(args):
    if not args:
        return False
    sub, rest = args[0], args[1:]
    if sub in ("ps", "images", "version", "info"):
        return True
    if sub == "logs":
        return not (_has(rest, "--follow") or _short(rest, "f"))
    if sub == "stats":
        return "--no-stream" in rest
    if sub == "top":
        return len(rest) == 1
    if sub in ("network", "volume"):
        return rest[:1] == ["ls"]
    if sub == "system":
        return rest[:1] == ["df"]
    if sub == "compose":
        while len(rest) > 1 and rest[0] in ("-p", "-f", "--project-name", "--file", "--project-directory"):
            rest = rest[2:]
        if rest[:1] in (["ps"], ["ls"]):
            return True
        return rest[:1] == ["logs"] and not (_has(rest, "--follow") or "-f" in rest)
    return False


def _git(args):
    while args[:1] == ["-C"] and len(args) > 1:
        args = args[2:]
    if not args:
        return False
    sub, rest = args[0], args[1:]
    if _has(rest, "--output", "--ext-diff", "--textconv", "--open-files", "--upload-pack",
            "--no-index", "-O"):
        return False
    if sub in ("status", "log", "diff", "show", "rev-parse", "rev-list", "ls-files", "blame",
               "shortlog", "describe"):
        return True
    if sub == "fetch":
        return all(a in ("origin", "--all", "-q") for a in rest)
    if sub == "branch":
        return all(a in ("-a", "-r", "-v", "-vv", "--all", "--list", "--show-current") for a in rest)
    if sub == "remote":
        return rest in ([], ["-v"])
    if sub == "stash":
        return rest[:1] == ["list"]
    return False


KANEO_TEXT_FLAGS = ("--description", "-d")


def _kaneo(args):
    if not args:
        return False
    sub, rest = args[0], args[1:]
    # The kaneo CLI builds SQL by concatenation: only free text may carry quotes.
    free = set()
    if sub in ("add", "create"):
        free = {i + 1 for i, a in enumerate(rest) if a in KANEO_TEXT_FLAGS}
    if sub not in ("add", "create", "comment", "add-comment", "c"):
        if not all(re.fullmatch(r"[\w .,=-]*", a) for a in rest):
            return False
    elif any(re.search(r"[\\]|';|--\s|/\*", a) for i, a in enumerate(rest) if i not in free):
        return False
    if sub in ("get", "show", "list", "ls", "comments", "list-comments", "tree", "users"):
        return True
    # An assignee, a status or an @mention makes kaneo-dispatch start an agent.
    if any("@" in a for a in rest):
        return False
    flags = [a.split("=", 1)[0] for a in rest if a.startswith("-")]
    if sub in ("add", "create"):
        return all(f in ("--project", "-p", "--priority", "--labels", "-l", "--description", "-d",
                         "--parent") for f in flags)
    if sub in ("comment", "add-comment", "c"):
        return all(f in ("--author", "-a", "--project", "-p") for f in flags)
    return False


def _allowed(argv):
    name, args = argv[0], argv[1:]
    if "/" in name:
        if os.path.dirname(name) not in SYSTEM_BINS:
            return False
        name = os.path.basename(name)
    if name in PLAIN:
        return not (name == "printf" and "-v" in args)
    if name == "ps":
        return _ps(args)
    if name == "grep":
        return not (_short(args, "rRd") or _has(args, "--recursive", "--dereference-recursive",
                                                  "--directories"))
    if name == "find":
        return not any(a in ("-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0",
                             "-fprintf", "-fls") for a in args)
    if name == "sort":
        return not (_short(args, "oT") or _has(args, "--output", "--compress-program", "--temporary"))
    if name == "uniq":
        return len([a for a in args if not a.startswith("-")]) <= 1
    if name == "file":
        return not (_short(args, "C") or "--compile" in args)
    if name == "date":
        return all(re.match(r"^(\+.*|-u|-R|--utc|-I.*|--iso-8601.*)$", a) for a in args)
    if name == "dmesg":
        return all(a in ("-T", "-t") for a in args)
    if name == "journalctl":
        return not (_has(args, "--vacuum", "--rotate", "--flush", "--sync", "--relinquish", "--cursor-file",
                         "--setup-keys", "--update-catalog", "--follow") or _short(args, "f"))
    if name == "ip":
        words = {"-4", "-6", "-br", "-brief", "-s", "addr", "a", "address", "route", "r", "link",
                 "neigh", "rule", "show", "list"}
        return all(a in words for a in args)
    if name == "ss":
        return not (_short(args, "KD") or _has(args, "--kill", "--diag"))
    if name == "dumpsys":
        return len(args) == 1 and args[0] in ("battery", "meminfo", "cpuinfo", "diskstats")
    if name == "mount":
        return not args
    if name in ("mkdir", "touch"):
        paths = [a for a in args if a != "-p"]
        return bool(paths) and all(not p.startswith("-") and in_scratch(p) for p in paths)
    if name == "docker":
        return _docker(args)
    if name == "git":
        return _git(args)
    if name == "kaneo":
        return _kaneo(args)
    if name == "asv":
        return args[:1] in (["log"], ["status"], ["find"], ["show"])
    if name == "nsenter":
        return _nsenter(args)
    return False


def _nsenter(args):
    if args[:2] != ["-t", "1"]:
        return False
    args = args[2:]
    while args and args[0] in ("-m", "-u", "-i", "-n", "-p"):
        args = args[1:]
    if args[:1] == ["--"]:
        args = args[1:]
    return bool(args) and os.path.basename(args[0]) != "nsenter" and _allowed(args)


def classify(command):
    if any(unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") and c not in "\n\t" for c in command):
        return Verdict("deny", "caracteres ocultos no comando", [])
    try:
        segments = parse(command)
    except NeedsShell as exc:
        return Verdict("approve", str(exc), [])
    safe = True
    for seg in segments:
        safe = safe and _allowed(seg.argv)
        for _, path, _ in seg.redirects:
            safe = safe and (path in ("&1", "/dev/null") or in_scratch(path))
    if not safe:
        return Verdict("approve", "não reconhecido como somente leitura", [])
    # -C moves git's base directory for relative secret paths.
    for seg in segments:
        cwd = "/root"
        for index, token in enumerate(seg.argv[1:], 1):
            if seg.argv[index - 1] == "-C":
                cwd = os.path.join(cwd, token)
            if is_secret_path(token, cwd):
                return Verdict("deny", "acesso a arquivo de segredo", [])
    return Verdict("allow", "somente leitura", segments)
