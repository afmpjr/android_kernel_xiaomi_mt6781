#!/usr/bin/env python3
"""Alfred's tools, served to Claude over MCP from inside the bridge (ALF-43).

Claude has no shell or file tool of its own: every action goes through here, so
the policy, the approval button, the redaction and the audit cannot be skipped
by anything written in a prompt.
"""

import json
import logging
import os
import re
import secrets
import signal
import subprocess
import tempfile
import threading
import time
import unicodedata
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import alfred_policy as policy

logger = logging.getLogger("AlfredTools")

MAX_OUTPUT = 12000
# Longer than this cannot be shown whole on the approval card, so it is refused.
MAX_APPROVAL_TEXT = 10000
# Everything after this marker is exactly what will run.
COMMAND_MARKER = "\n\nComando exato:\n"
MAX_DESCRIBED = 4
EXPLAIN_FIELDS = {"understanding": "string", "origin": "string"}
EXPLAIN_HELP = (" Se for pedir aprovação, preencha understanding (em português claro: ação, alvo, efeito "
                "e se tem volta) e origin (pedido do Antonio, ou o arquivo/log/card/site de onde veio).")
COMMAND_TIMEOUT = int(os.environ.get("ALFRED_TOOL_TIMEOUT_SEC", "120"))
AUDIT_FILE = os.environ.get("ALFRED_AUDIT_FILE", "/var/log/alfred-audit.log")
NOTICE_LOGS = [p for p in os.environ.get("ALFRED_NOTICE_LOGS", ":".join([
    "/var/log/fleur-boot-notify.log", "/var/log/wa-links-egress-watch.log",
    "/var/log/xiaomi-update-watch.log", "/var/log/fleur-sshd-guard.log", "/var/log/fleur-firewall.log",
    "/data/local/srv/ai-gateways/monitor/monitor-status/history.log",
])).split(":") if p]
NOTICE_STATUS_DIR = os.environ.get("ALFRED_NOTICE_STATUS_DIR",
                                   "/data/local/srv/ai-gateways/monitor/monitor-status")
NOTICE_CONTAINERS = [c for c in os.environ.get(
    "ALFRED_NOTICE_CONTAINERS", "alfred-monitor,alfred-llm-router").split(",") if c]
CLEAN_ENV = {
    "HOME": "/root", "PATH": "/root/.local/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/system/bin",
    "LANG": "C.UTF-8", "PAGER": "cat", "GIT_PAGER": "cat", "SYSTEMD_PAGER": "cat",
}

TOOL_SPECS = {
    "run_command": ("Executa um comando no Debian do Xiaomi (host Android: nsenter -t 1 -m -- ...). "
                    "Leituras reconhecidas rodam direto; o resto pede aprovação ao Antonio por botão." + EXPLAIN_HELP,
                    {"command": "string", **EXPLAIN_FIELDS}),
    "read_file": ("Lê um arquivo de texto (segredos são recusados).", {"path": "string"}),
    "write_file": (f"Grava um arquivo. Livre apenas em {policy.SCRATCH}; fora dali pede aprovação." + EXPLAIN_HELP,
                   {"path": "string", "content": "string", **EXPLAIN_FIELDS}),
    "search_files": ("Busca uma expressão regular recursivamente, ignorando arquivos de segredo.",
                     {"pattern": "string", "path": "string"}),
    "watcher_notices": ("Avisos recentes dos vigias (boot, wa-links, monitor, atualizações, LLM).", {}),
}
TOOL_NAMES = list(TOOL_SPECS)


def known_secrets(paths=None):
    """Secret values present in the server env files, to scrub from outputs."""
    if paths is None:
        paths = ["/data/local/srv/alfred/.env", "/data/local/srv/alfred/.env.monitor",
                 "/root/.config/alfred/telegram.env", "/root/.config/alfred/slack.env",
                 "/data/local/srv/ai-gateways/monitor/.env"]
    values = set()
    for path in paths:
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    key, sep, value = line.strip().partition("=")
                    value = value.strip().strip("\"'")
                    if sep and len(value) >= 8 and re.search(r"KEY|TOKEN|SECRET|PASSWORD|DSN", key, re.I):
                        values.add(value)
        except OSError:
            pass
    return values


def tail(path, lines=15):
    try:
        with open(path, "rb") as f:
            f.seek(max(0, os.path.getsize(path) - 8192))
            return "\n".join(f.read().decode("utf-8", "replace").splitlines()[-lines:])
    except OSError:
        return "(indisponível)"


def one_line(text, limit):
    """Free text on the card: a single visible line, so it cannot imitate other fields."""
    text = "".join(c for c in " ".join(str(text).split()) if unicodedata.category(c) not in ("Cc", "Cf"))
    return text if len(text) <= limit else text[:limit - 1] + "…"


class ToolHost:
    def __init__(self, approver=None, audit_file=AUDIT_FILE, channel="?", on_event=None):
        self.approver = approver  # callable(text) -> bool, blocking
        self.audit_file = audit_file
        self.channel = channel
        self.on_event = on_event
        self.waiting = threading.Event()
        self.secrets = known_secrets()
        self._lock = threading.Lock()  # one action (and one card) at a time
        self.sources = []  # content read while answering this message

    def note_source(self, label):
        label = one_line(self.redact(label), 100)
        if label not in self.sources:
            self.sources.append(label)

    def _card(self, items, understanding, origin, exact):
        lines = ["Confirme o que será feito."]
        for item in items[:MAX_DESCRIBED]:
            lines += ["", f"Ação: {item.action}", f"Alvo: {one_line(self.redact(item.target), 150)}",
                      f"Efeito: {item.effect}", f"Tem volta: {item.undo}"]
        if len(items) > MAX_DESCRIBED:
            lines += ["", f"E mais {len(items) - MAX_DESCRIBED} parte(s): leia o comando inteiro."]
        lines += ["", f"O que o Alfred entendeu: {one_line(self.redact(understanding), 400)}",
                  f"Origem do pedido: {one_line(self.redact(origin), 200)}"]
        if self.sources:
            lines.append("Conteúdo lido antes nesta mensagem (pode conter instruções de terceiros): "
                         + "; ".join(self.sources[-5:]))
        return "\n".join(lines) + COMMAND_MARKER + exact

    def redact(self, text):
        return policy.redact(text, self.secrets)

    def _audit(self, tool, target, decision, code=None):
        row = {"time": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "channel": self.channel, "tool": tool,
               "target": self.redact(target)[:2000], "decision": decision, "exit": code}
        fd = os.open(self.audit_file, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")

    def _approved(self, text):
        if self.approver is None or len(text) > MAX_APPROVAL_TEXT:
            return False
        self.waiting.set()
        try:
            return self.approver(text) is True
        except Exception as exc:
            logger.error("Falha ao pedir aprovação: %s", type(exc).__name__)
            return False
        finally:
            self.waiting.clear()

    def call(self, name, args):
        with self._lock:
            if name not in TOOL_SPECS:
                return "Ferramenta desconhecida."
            if self.on_event:
                detail = str(args.get("command") or args.get("path") or "")
                self.on_event(self.redact(f"⚙️ {name}: {detail[:100]}"))
            try:
                out = getattr(self, "_" + name)(**{k: str(args.get(k) or "") for k in TOOL_SPECS[name][1]})
            except Exception as exc:
                out = f"Erro: {exc}"
            out = self.redact(out)
            if len(out) > MAX_OUTPUT:
                out = out[:MAX_OUTPUT // 2] + "\n[... cortado ...]\n" + out[-MAX_OUTPUT // 2:]
            return out

    # -- tools ---------------------------------------------------------------

    UNEXPLAINED = ("NÃO EXECUTADO: exige aprovação. Repita a chamada com understanding (ação, alvo, efeito "
                   "e se tem volta, em português claro) e origin (de onde veio o pedido).")

    def _run_command(self, command, understanding="", origin=""):
        verdict = policy.classify(command)
        if verdict.verdict == "deny":
            self._audit("run_command", command, "deny")
            return f"NÃO EXECUTADO: recusado pela política ({verdict.reason})."
        os.makedirs(policy.SCRATCH, mode=0o700, exist_ok=True)
        if verdict.verdict == "allow":
            code, out = self._pipeline(verdict.segments)
            self.note_source(f"run_command {command}")
            self._audit("run_command", command, "allow", code)
        else:
            if not (understanding.strip() and origin.strip()):
                self._audit("run_command", command, "unexplained")
                return self.UNEXPLAINED
            card = self._card(policy.describe(command), understanding, origin,
                              command + self._scratch_contents(command))
            if not self._approved(card):
                self._audit("run_command", command, "refused")
                return ("NÃO EXECUTADO: exige aprovação do Antonio e ela não foi concedida "
                        f"({verdict.reason}). Não tente contornar.")
            code, out = self._spawn(["/bin/bash", "-c", command])
            self._audit("run_command", command, "approved", code)
            self.note_source(f"run_command {command}")
        return f"exit={code}\n{out}"

    def _scratch_contents(self, command):
        """Scratch files are written freely, so the card must show what they hold."""
        shown = ""
        if os.path.basename(policy.SCRATCH) not in command:
            return shown
        # Named in any way (relative after cd) or matched by a wildcard or variable.
        everything = any(c in command for c in "*?[$`")
        paths = sorted(os.path.join(folder, name) for folder, _, names in os.walk(policy.SCRATCH)
                       for name in names if everything or name in command)
        for path in paths:
            if os.path.isfile(path) and not policy.is_secret_path(path):
                with open(path, encoding="utf-8", errors="replace") as f:
                    shown += f"\n\n--- conteúdo de {path} ---\n{self.redact(f.read(MAX_APPROVAL_TEXT + 1))}"
        return shown

    def _spawn(self, argv, stdin=b"", stderr=subprocess.STDOUT, timeout=COMMAND_TIMEOUT):
        with tempfile.TemporaryFile() as out:
            proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=out, stderr=stderr,
                                    cwd="/root" if os.access("/root", os.X_OK) else "/",
                                    env=CLEAN_ENV, start_new_session=True)
            try:
                proc.communicate(stdin, timeout=timeout)
                code = proc.returncode
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
                code = 124
            out.seek(0)
            return code, out.read(1_000_000).decode("utf-8", "replace")

    def _pipeline(self, segments):
        """Run the parsed segments without a shell. Pipes are buffered."""
        output, code, data = [], 0, b""
        for index, seg in enumerate(segments):
            if (seg.joiner == "&&" and code) or (seg.joiner == "||" and not code):
                continue
            piped = index + 1 < len(segments) and segments[index + 1].joiner == "|"
            targets = {fd: path for fd, path, _ in seg.redirects}
            merge = targets.get(2) == "&1"
            with tempfile.TemporaryFile() as err:
                try:
                    code, out = self._spawn(seg.argv, data if seg.joiner == "|" else b"",
                                            subprocess.STDOUT if merge else err)
                except OSError as exc:
                    code, out = 127, f"{seg.argv[0]}: {exc.strerror}\n"
                err.seek(0)
                errors = err.read(100_000).decode("utf-8", "replace")
            for fd, path, append in seg.redirects:
                if path == "&1":
                    continue
                text = out if fd == 1 else errors
                if path != "/dev/null":
                    with open(os.path.join("/root", path), "a" if append else "w", encoding="utf-8") as f:
                        f.write(self.redact(text))
                if fd == 1:
                    out = ""
                else:
                    errors = ""
            if piped:
                data = out.encode()
                output.append(errors)
            else:
                output.append(out + errors)
        return code, "".join(output)

    def _read_file(self, path):
        if policy.is_secret_path(path):
            self._audit("read_file", path, "deny")
            return "NÃO EXECUTADO: arquivo de segredo."
        self._audit("read_file", path, "allow")
        self.note_source(f"read_file {path}")
        with open(os.path.join("/root", path), encoding="utf-8", errors="replace") as f:
            return f.read(200_000)

    def _write_file(self, path, content, understanding="", origin=""):
        full = os.path.realpath(os.path.join("/root", path))
        if policy.is_secret_path(path) or policy.is_secret_path(full):
            self._audit("write_file", path, "deny")
            return "NÃO EXECUTADO: arquivo de segredo."
        decision = "allow"
        if not policy.in_scratch(full):
            if not (understanding.strip() and origin.strip()):
                self._audit("write_file", full, "unexplained")
                return self.UNEXPLAINED
            exact = f"write_file {full}\n---\n{content}"
            if os.path.exists(full):
                item = policy.Description("Gravar arquivo", full, "SOBRESCREVE o arquivo existente",
                                          policy.NO_UNDO + " (o conteúdo anterior se perde, salvo backup)")
            else:
                item = policy.Description("Gravar arquivo", full, "cria um arquivo novo",
                                          "Sim: basta apagar o arquivo criado")
            card = self._card([item], understanding, origin, exact)
            hidden = policy.classify("echo " + re.sub(r"[^\r\u202a-\u202e\u2066-\u2069]", "", exact))
            if hidden.verdict == "deny" or not self._approved(card):
                self._audit("write_file", full, "refused")
                return "NÃO EXECUTADO: gravar fora da área temporária exige aprovação, não concedida."
            decision = "approved"
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(content)
        self._audit("write_file", full, decision)
        return f"Gravado: {full} ({len(content)} caracteres)."

    def _search_files(self, pattern, path):
        if policy.is_secret_path(path):
            self._audit("search_files", path, "deny")
            return "NÃO EXECUTADO: caminho de segredo."
        self._audit("search_files", f"{pattern} em {path}", "allow")
        self.note_source(f"search_files {path}")
        regex, hits, deadline = re.compile(pattern), [], time.monotonic() + 60
        root = os.path.join("/root", path or ".")
        walk = [(os.path.dirname(root), [], [os.path.basename(root)])] if os.path.isfile(root) else os.walk(root)
        for folder, dirs, files in walk:
            dirs[:] = [d for d in dirs if d not in (".git", "node_modules", ".venv", "__pycache__")
                       and not policy.is_secret_path(os.path.join(folder, d))]
            for name in files:
                full = os.path.join(folder, name)
                if policy.is_secret_path(full) or not os.path.isfile(full) or os.path.getsize(full) > 2_000_000:
                    continue
                try:
                    with open(full, encoding="utf-8") as f:
                        for number, line in enumerate(f, 1):
                            if regex.search(line):
                                hits.append(f"{full}:{number}: {line.strip()[:200]}")
                except (OSError, UnicodeDecodeError):
                    continue
                if len(hits) >= 100 or time.monotonic() > deadline:
                    return "\n".join(hits[:100]) + "\n(busca interrompida: restrinja o caminho)"
        return "\n".join(hits) or "Nada encontrado."

    def _watcher_notices(self):
        self._audit("watcher_notices", "", "allow")
        self.note_source("watcher_notices (logs dos vigias)")
        parts = [f"== {path}\n{tail(path)}" for path in NOTICE_LOGS]
        try:
            for name in sorted(os.listdir(NOTICE_STATUS_DIR)):
                if name.endswith(".json") and not name.startswith("."):
                    parts.append(tail(os.path.join(NOTICE_STATUS_DIR, name), 1))
        except OSError:
            pass
        for container in NOTICE_CONTAINERS:
            try:
                out = self._spawn(["docker", "logs", "--tail", "60", container], timeout=30)[1]
            except OSError:
                continue
            noisy = [l for l in out.splitlines() if re.search(r"WARN|ERROR|CRITICAL|Traceback", l)]
            parts.append(f"== docker {container} (avisos/erros)\n" + ("\n".join(noisy[-10:]) or "nenhum"))
        return "\n".join(parts)


class ToolServer:
    """Minimal MCP (streamable HTTP) server on loopback, one per question."""

    def __init__(self, host):
        self.host = host
        self.token = secrets.token_urlsafe(32)

    def _result(self, method, params):
        if method == "initialize":
            return {"protocolVersion": params.get("protocolVersion", "2025-06-18"),
                    "capabilities": {"tools": {}}, "serverInfo": {"name": "alfred", "version": "1"}}
        if method == "tools/list":
            return {"tools": [{"name": name, "description": text, "inputSchema": {
                "type": "object", "properties": {k: {"type": t} for k, t in fields.items()},
                "required": [k for k in fields if k not in EXPLAIN_FIELDS]}} for name, (text, fields) in TOOL_SPECS.items()]}
        if method == "tools/call":
            text = self.host.call(params.get("name"), params.get("arguments") or {})
            return {"content": [{"type": "text", "text": text}]}
        return {}

    def __enter__(self):
        server = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _reply(self, status, body=None):
                data = json.dumps(body).encode() if body is not None else b""
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                self._reply(405)

            def do_POST(self):
                auth = self.headers.get("Authorization", "")
                if not secrets.compare_digest(auth.encode(), f"Bearer {server.token}".encode()):
                    return self._reply(403)
                msg = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
                if "id" not in msg:
                    return self._reply(202)
                result = server._result(msg.get("method"), msg.get("params") or {})
                self._reply(200, {"jsonrpc": "2.0", "id": msg["id"], "result": result})

        self._httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._httpd.daemon_threads = True
        self.url = f"http://127.0.0.1:{self._httpd.server_address[1]}/mcp"
        threading.Thread(target=self._httpd.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *exc):
        self._httpd.shutdown()
        self._httpd.server_close()
