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
    r"^\.(netrc|npmrc|pgpass|bash_history)$|^(g?shadow)$|^acme\.json$|secrets?($|\.)|\.id_ed25519", re.I)
SECRET_DIRS = ("/root/.config", "/root/.ssh", "/root/.docker", "/root/.gnupg", "/root/.gemini",
               "/root/.claude.json", "/root/.claude-secondary", "/root/.claude-third", "/data/adb",
               "/etc/ssh", "/data/misc/wifi", "/data/misc/apexdata/com.android.wifi", "/data/misc/keystore",
               "/data/data", "/data/user", "/data/system", "/var/lib/docker/containers",
               "/var/lib/docker/volumes", "/dev/block", "/dev/mem", "/proc/kcore", "/data_mirror",
               "/data/local/srv/wa-links/evolution_instances", "/data/local/srv/ai-gateways/freellmapi-data",
               "/data/local/srv/edge/acme", "/data/local/srv/edge/certs")
PROC_PRIVATE = re.compile(r"^/proc/[^/]+(/task/[^/]+)?/(environ|mem|root|fd|cwd|map_files)(/|$)")


def is_secret_path(token, cwd="/root"):
    parts = {token, token.split("=", 1)[-1], token.split(":", 1)[-1]}
    if re.match(r"-[A-Za-z].", token):
        parts.add(token[2:])  # value glued to a short option, as in -f/path
    for part in parts:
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


# GNU tools and git accept abbreviated long options (--outp for --output), so a
# deny list cannot work: only these exact spellings run without a button.
LONG_OPTIONS = {name: frozenset("--" + o for o in options.split()) for name, options in {
    "git": "oneline stat graph all decorate since until author grep format pretty name-only name-status "
           "numstat shortstat max-count porcelain short branch abbrev-ref show-toplevel count list "
           "show-current cached staged no-color date reverse first-parent merges no-merges patch verify "
           "tags left-right follow others exclude-standard untracked-files summary abbrev-commit",
    "grep": "ignore-case line-number invert-match count extended-regexp fixed-strings only-matching "
            "word-regexp files-with-matches max-count after-context before-context context color regexp "
            "quiet no-filename with-filename",
    "sort": "numeric-sort reverse unique key field-separator human-numeric-sort version-sort ignore-case",
    "file": "brief mime mime-type mime-encoding dereference",
    "journalctl": "since until unit lines no-pager boot priority grep output identifier dmesg disk-usage "
                  "list-boots reverse user-unit system",
    "ss": "listening tcp udp numeric processes all summary extended",
}.items()}
# Places Alfred (or anyone) can write without a button.
WRITABLE = ("/tmp", "/var/tmp", "/dev/shm")


def _writable(path):
    full = os.path.realpath(os.path.join("/root", path))
    return any(full == d or full.startswith(d + "/") for d in map(os.path.realpath, WRITABLE))


def _work_tree(path):
    while not os.path.exists(os.path.join(path, ".git")):
        if path == os.path.dirname(path):
            return False
        path = os.path.dirname(path)
    return True


def in_scratch(path, cwd="/root"):
    full = os.path.realpath(os.path.join(cwd, path))
    return full.startswith(os.path.realpath(SCRATCH) + "/") or full == os.path.realpath(SCRATCH)


def _ps(args):
    if any("environ" in a for a in args):
        return False
    value = False
    for a in args:
        if value:
            value = False
        elif a.startswith("-"):
            # procps rereads an invalid cluster such as -auxe as BSD, where "e" shows environments.
            if "e" in a and a not in ("-e", "-ef", "-eF", "-eo", "-ely", "-eLf"):
                return False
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
            if _writable(rest[1]):
                return False
            rest = rest[2:]
        if rest[:1] in (["ps"], ["ls"]):
            return True
        return rest[:1] == ["logs"] and not (_has(rest, "--follow") or "-f" in rest)
    return False


def _git(args):
    repo = "/root"
    while args[:1] == ["-C"] and len(args) > 1:
        repo = os.path.normpath(os.path.join(repo, args[1]))
        args = args[2:]
    # A repository's own config can run programs, so it must not be one Alfred can write.
    if _writable(repo):
        return False
    if not args:
        return False
    sub, rest = args[0], args[1:]
    if _has(rest, "-O"):
        return False
    if sub == "fetch":
        return all(a in ("origin", "--all", "-q") for a in rest)
    # Outside a work tree "diff" compares any two paths, recursively.
    if sub == "diff" and any(a.startswith("/") or ".." in a.split("/") for a in rest):
        return False
    if sub == "diff" and any(not a.startswith("-") for a in rest) and not _work_tree(repo):
        return False
    if sub in ("status", "log", "diff", "show", "rev-parse", "rev-list", "ls-files", "blame",
               "shortlog", "describe"):
        return True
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


def _long_ok(name, args):
    return all(a.split("=", 1)[0] in LONG_OPTIONS[name] for a in args if a.startswith("--") and a != "--")


def _allowed(argv):
    name, args = argv[0], argv[1:]
    if "/" in name:
        if os.path.dirname(name) not in SYSTEM_BINS:
            return False
        name = os.path.basename(name)
    if name in LONG_OPTIONS and name != "git" and not _long_ok(name, args):
        return False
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
        # "-" is stdin and everything after "--" is a file: a second one is written to.
        end = args.index("--") if "--" in args else len(args)
        files = [a for a in args[:end] if a == "-" or not a.startswith("-")] + args[end + 1:]
        return len(files) <= 1
    if name == "file":
        return not _short(args, "Cf")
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
        return _long_ok("git", args) and _git(args)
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
    # Paths mean something else in the host's mounts, so nothing that writes.
    return bool(args) and os.path.basename(args[0]) not in ("nsenter", "mkdir", "touch") and _allowed(args)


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


# -- plain-language description for the approval card --------------------------

class Description(NamedTuple):
    action: str
    target: str
    effect: str
    undo: str


NO_UNDO = "NÃO tem volta"
UNKNOWN_UNDO = "NÃO SEI: considere que não tem volta"
PARTIAL = "Em parte"

# Ordered from worst to mildest: the first match describes a part of the command.
RULES = [(re.compile(pattern, re.I), action, effect, undo) for pattern, action, effect, undo in (
    (r"\bdocker\b.*\b(volume\s+(rm|prune)|system\s+prune|down\b.*\s(-v|--volumes))",
     "Apagar dados/volumes do Docker", "os dados guardados nos volumes são destruídos",
     NO_UNDO + " (só com backup)"),
    (r"\b(drop|truncate)\s+(table|database|schema)|\bdelete\s+from\b|\b(alter\s+table|update\s+\w+\s+set)\b|"
     r"\bdropdb\b|\b(alembic|migrate)\b",
     "Apagar ou alterar dados no banco", "registros ou estrutura do banco mudam", NO_UNDO + " (só com backup)"),
    (r"\b(mkfs\S*|dd|shred|wipefs)\b", "Sobrescrever disco ou arquivo", "o conteúdo anterior é destruído", NO_UNDO),
    (r"\bgit\b.*\bpush\b.*(\s-f\b|--force|--delete|--mirror|\s\+\S)", "Sobrescrever o histórico remoto",
     "commits no servidor podem ser perdidos", NO_UNDO + " (salvo se houver outra cópia)"),
    (r"\bgit\b.*\b(reset\s+--hard|clean\b|checkout\b|restore\b|branch\s+-D|stash\s+(drop|clear))",
     "Descartar trabalho no git", "alterações ou branches locais são descartados", NO_UNDO),
    (r"(^|[\s/'\"])(rm|rmdir|unlink)\s|\s-delete\b", "Apagar arquivos", "o alvo é removido do disco",
     NO_UNDO + " (só com backup)"),
    (r"\b(curl|wget|scp|rsync|ssh|nc|mail|sendmail)\b|sendMessage|postMessage", "Acessar a rede ou enviar mensagem",
     "dados ou mensagens podem sair do servidor para terceiros", NO_UNDO + " para o que for enviado"),
    (r"\b(reboot|shutdown|poweroff|halt)\b", "Reiniciar ou desligar o aparelho", "todos os serviços caem",
     PARTIAL + ": volta ao religar; desligado pode exigir acesso físico"),
    (r"\b(iptables|ip6tables|nft|ufw|sshd|ifconfig)\b|\bip\s+(link|addr|route|rule)\s+(set|add|del|flush)|"
     r"\bsvc\s+(wifi|data)\b", "Mudar rede, firewall ou SSH", "o acesso remoto ao servidor pode ser cortado",
     PARTIAL + ": desfazer pode exigir acesso local"),
    (r"\bdocker\b.*\b(stop|kill|restart|rm|down|up|pause|recreate)\b", "Parar ou recriar containers",
     "o serviço pode ficar indisponível", PARTIAL + ": dá para religar; dados fora de volumes se perdem"),
    (r"\bgit\b.*\b(push|merge|pull|rebase|commit)\b", "Publicar ou mesclar código",
     "o histórico do repositório muda", PARTIAL + ": exige um novo commit ou reversão"),
    (r"\bkaneo\b", "Alterar cards ou acionar agentes no Kaneo", "pode iniciar um agente que age sozinho",
     PARTIAL + ": o card volta atrás, o que o agente fizer não"),
    (r"\b(kill|pkill|killall|systemctl|service)\b", "Parar ou mudar processos e serviços",
     "um serviço pode parar", PARTIAL + ": dá para iniciar de novo"),
    (r">", "Gravar em arquivo", "o conteúdo do destino é criado ou substituído",
     NO_UNDO + " se o arquivo já existir"),
)]


def describe(command):
    """What each part of a command does, worst first. Never claims more than it knows."""
    found = []
    for part in re.split(r"&&|\|\||[;|\n]|(?<![>&])&(?!\d)", command):
        part = part.strip()
        if not part:
            continue
        for rank, (pattern, action, effect, undo) in enumerate(RULES):
            if pattern.search(part):
                found.append((rank if undo.startswith(NO_UNDO) else rank + 200, Description(action, part, effect, undo)))
                break
        else:
            if classify(part).verdict != "allow":
                found.append((100, Description("Comando não reconhecido como somente leitura", part,
                                               "efeito não identificado automaticamente", UNKNOWN_UNDO)))
    if not found:
        found.append((100, Description("Comando não reconhecido como somente leitura", command,
                                       "efeito não identificado automaticamente", UNKNOWN_UNDO)))
    return [item for _, item in sorted(found, key=lambda pair: pair[0])]
