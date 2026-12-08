#!/home/afmpjr/Work/alfred/.venv/bin/python
"""Alfred Slack Bridge (Decisão 51)
Ponte resiliente e desacoplada entre o Slack e o Antigravity CLI (agy).
Executa Socket Mode do Slack no host e canaliza mensagens para sessões persistidas do Alfred.
"""

import asyncio
import json
import logging
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from typing import Any, Callable, Dict, List, Optional, Set, Tuple, Union

import httpx
import websockets

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from approval_core import (
    ApprovalManager,
    DEFAULT_ANTONIO_SLACK_IDS,
    execute_command_safely,
    is_authorized_slack_user,
    render_approval_card,
    render_resolved_card,
)

# Configurações de Caminhos e Defaults
CONFIG_FILE = os.path.expanduser("~/.config/alfred/slack.env")
FALLBACK_ENV_FILE = "/home/afmpjr/Work/alfred/.env"
CONFIG_DIR = os.path.expanduser("~/.config/alfred")
SESSIONS_DIR = os.path.join(CONFIG_DIR, "sessions")
LOCK_FILE = os.path.join(CONFIG_DIR, "session.lock")
AGY_BIN_FALLBACK = os.path.expanduser("~/.local/share/mise/installs/agy/latest/agy")
DEFAULT_PERSONA = "/alfred"
DEDUP_WINDOW_SEC = 600.0

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] [Alfred-Slack-Bridge] %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
logger = logging.getLogger("AlfredSlackBridge")

_seen: Dict[str, float] = {}
MENTION_RE = re.compile(r"<@[UW][A-Z0-9]+>\s*")
SLACK_FORMAT_INSTRUCTION = (
    "Formate as respostas exclusivamente no padrão mrkdwn do Slack: "
    "use *negrito* com apenas um asterisco, _itálico_ com underscore, "
    "links como <url|texto>, nunca use hashtags (#, ##, ###) para títulos — use *Título* em linha destacada."
)


def strip_mention(text: str) -> str:
    """Remove <@U123> do início/fim da mensagem."""
    return MENTION_RE.sub("", text or "").strip()


def markdown_to_slack(text: str) -> str:
    """Converte formatação Markdown padrão para Slack mrkdwn determinístico.

    1. Preserva blocos de código (```...```) e inline code (`...`) via placeholders
       para evitar alteração de sua sintaxe interna.
    2. Converte marcadores de lista com asterisco (* item) para bullet (• item).
    3. Converte cabeçalhos Markdown (# Título) para negrito Slack (*Título*).
    4. Converte links [label](url) para <url|label>.
    5. Converte negrito Markdown **texto** para negrito Slack *texto*.
    6. Converte itálico __texto__ para itálico Slack _texto_.
    7. Restaura blocos de código e inline code intactos.
    """
    if not text:
        return ""

    placeholders: Dict[str, str] = {}
    counter = 0

    def save_block(match: re.Match) -> str:
        nonlocal counter
        token = f"§§SLACK_CB_{counter}§§"
        counter += 1
        placeholders[token] = match.group(0)
        return token

    def save_inline(match: re.Match) -> str:
        nonlocal counter
        token = f"§§SLACK_IC_{counter}§§"
        counter += 1
        placeholders[token] = match.group(0)
        return token

    # 1. Preservar blocos de código com crases triplas
    text = re.sub(r"```[\s\S]*?```", save_block, text)

    # 2. Preservar inline code com crase única
    text = re.sub(r"`[^`\n]+`", save_inline, text)

    # 3. Marcadores de lista com asterisco no início de linha -> bullet Slack
    text = re.sub(r"^([ \t]*)\*[ \t]+", r"\1• ", text, flags=re.MULTILINE)

    # 4. Cabeçalhos Markdown (# ... ######) -> negrito Slack *Título*
    def _header_sub(m: re.Match) -> str:
        indent = m.group(1)
        content = m.group(2).strip()
        # Se já tiver marcadores de negrito ao redor, normaliza
        if content.startswith("**") and content.endswith("**") and len(content) >= 4:
            content = content[2:-2].strip()
        elif content.startswith("*") and content.endswith("*") and len(content) >= 2:
            content = content[1:-1].strip()
        return f"{indent}*{content}*"

    text = re.sub(r"^([ \t]*)#{1,6}[ \t]+(.+?)[ \t]*$", _header_sub, text, flags=re.MULTILINE)

    # 5. Links Markdown [label](url) -> <url|label>
    text = re.sub(r"\[([^\]\n]+)\]\(([^)\s]+)\)", r"<\2|\1>", text)

    # 6. Negrito Markdown **texto** -> *texto*
    text = re.sub(r"\*\*(.+?)\*\*", r"*\1*", text)

    # 7. Itálico Markdown __texto__ -> _texto_
    text = re.sub(r"__(.+?)__", r"_\1_", text)

    # 8. Restaurar blocos de código e inline code intactos
    for token, original in placeholders.items():
        text = text.replace(token, original)

    return text


def extract_intent_summary(text: str) -> str:
    """Extrai um resumo conciso e cavalheiro da intenção do usuário para a mensagem cabeça."""
    cleaned = strip_mention(text).strip()
    if not cleaned:
        return "processar sua solicitação"

    # Remove pontuação final redundante
    core = re.sub(r"[?!.]+$", "", cleaned).strip()
    lower = core.lower()

    # Padrões mapeados prioritários
    if re.search(r"\b(status|situacao|situacão|como est[aá]|como andam?)\b", lower):
        subj = re.sub(r"^(qual\s+[oa]\s+|como\s+est[aá]\s+[oa]?\s*|verifique\s+[oa]?\s*)", "", lower).strip()
        if not subj:
            return "verificar o status dos serviços"
        if subj.startswith(("status", "situacao", "situação")):
            return f"verificar o {subj}"
        if lower.startswith("como est"):
            clean_s = re.sub(r"^[oa]s?\s+", "", subj).strip()
            return f"verificar a situação do {clean_s}"
        return f"verificar {subj}"

    if re.search(r"\b(cri[ae]|adicion[ae]|nov[ao])\b.*\b(tarefa|task|card|issue)\b", lower):
        return "criar a tarefa solicitada"

    if re.search(r"\b(list[ae]|mostr[ae]|quais|veja)\b.*\b(tarefa|task|card|kanban|kaneo)\b", lower):
        return "consultar as tarefas no Kaneo"

    if re.search(r"\b(log|logs|journal|telemetria)\b", lower):
        return "consultar os registros de telemetria"

    if re.search(r"\b(test[ae]|rod[ae]|execut[ae])\b.*\b(teste|tests|pytest|suite)\b", lower):
        return "executar a suíte de testes"

    if re.search(r"\b(deploy|implant[ae]|public[ae])\b", lower):
        return "verificar o processo de deploy"

    if re.search(r"\b(analis[ae]|audit[ae]|investig[ae]|diagnostic[ae])\b", lower):
        return "analisar o diagnóstico solicitado"

    if re.search(r"\b(ajuda|help|socorro|comandos)\b", lower):
        return "apresentar os comandos e instruções de apoio"

    if re.search(r"\b(quem [eé] voc[eê]|o que voc[eê] faz)\b", lower):
        return "me apresentar e detalhar minhas atribuições"

    # Verbos imperativos comuns -> infinitivo
    words = core.split()
    first_word = words[0].lower()
    verb_infinitives = {
        "consulte": "consultar",
        "verifique": "verificar",
        "procure": "procurar",
        "busque": "buscar",
        "liste": "listar",
        "mostre": "mostrar",
        "leia": "ler",
        "escreva": "escrever",
        "gere": "gerar",
        "rode": "executar",
        "execute": "executar",
        "arrume": "corrigir",
        "corrija": "corrigir",
        "crie": "criar",
        "ajuste": "ajustar",
        "atualize": "atualizar",
        "reinicie": "reiniciar",
        "pare": "interromper",
    }
    if first_word in verb_infinitives:
        rest = " ".join(words[1:6]).strip()
        if rest:
            return f"{verb_infinitives[first_word]} {rest}"
        return f"{verb_infinitives[first_word]} as informações"

    if lower.startswith(("qual", "quais", "onde", "quando", "como", "quanto", "quantos")):
        short_q = " ".join(words[0:6]).strip()
        return f"averiguar {short_q}"

    if len(words) <= 7:
        return f"atender a: '{core}'"

    return "processar sua solicitação"


def parse_env_file(filepath: str) -> dict:
    config = {}
    if os.path.exists(filepath):
        try:
            with open(filepath, "r", encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if not line or line.startswith("#"):
                        continue
                    if "=" in line:
                        k, v = line.split("=", 1)
                        config[k.strip()] = v.strip().strip('"').strip("'")
        except Exception as e:
            logger.warning(f"Erro ao ler arquivo env {filepath}: {e}")
    return config


def load_config() -> dict:
    config = parse_env_file(FALLBACK_ENV_FILE)
    config.update(parse_env_file(CONFIG_FILE))

    app_token = config.get("SLACK_APP_TOKEN") or os.getenv("SLACK_APP_TOKEN")
    bot_token = config.get("SLACK_BOT_TOKEN") or os.getenv("SLACK_BOT_TOKEN")
    persona = config.get("AGY_PERSONA", DEFAULT_PERSONA)

    if not app_token:
        logger.critical("SLACK_APP_TOKEN não configurado!")
        sys.exit(1)
    if not bot_token:
        logger.critical("SLACK_BOT_TOKEN não configurado!")
        sys.exit(1)

    antonio_ids_raw = config.get("ANTONIO_USER_IDS") or os.getenv("ANTONIO_USER_IDS")
    if antonio_ids_raw:
        antonio_user_ids = {u.strip() for u in antonio_ids_raw.split(",") if u.strip()}
    else:
        antonio_user_ids = set(DEFAULT_ANTONIO_SLACK_IDS)

    return {
        "app_token": app_token,
        "bot_token": bot_token,
        "persona": persona,
        "antonio_user_ids": antonio_user_ids,
    }


def find_agy_binary() -> str:
    path = shutil.which("agy")
    if path and os.path.exists(path):
        return path
    if os.path.exists(AGY_BIN_FALLBACK):
        return AGY_BIN_FALLBACK
    local_bin = os.path.expanduser("~/.local/bin/agy")
    if os.path.exists(local_bin):
        return local_bin
    raise FileNotFoundError("Binário 'agy' não encontrado no PATH nem no fallback.")


def session_id_for_channel(channel_name: str) -> str:
    """Sessão estável por canal: a memória do projeto continua entre mensagens."""
    return f"slack-{(channel_name or 'geral').strip().lower()}"


def session_id_for_im(user_id: str) -> str:
    return f"slack-dm-{(user_id or 'u').strip().lower()}"


def project_slug_for_channel(channel_name: str, allowed: Optional[list] = None) -> Optional[str]:
    """Canal #proj-X -> slug do projeto (ex: #proj-rent -> rent)."""
    name = (channel_name or "").strip().lower()
    if not name.startswith("proj-"):
        return None
    slug = name[len("proj-"):]
    if allowed:
        lookup = {str(a).lower(): str(a) for a in allowed}
        return lookup.get(slug)
    return slug


def project_context_prefix(channel_name: str, slug: str) -> str:
    """Linha de contexto p/ o modelo saber que 'o projeto' = este projeto local."""
    return (
        f"[ORDEM: esta conversa vem do canal Slack #{channel_name}, dedicado ao projeto '{slug}'. "
        f"\"O projeto\", \"o readme\" e \"o código\" = ESSE projeto local. "
        f"Pergunta sobre O PROJETO: consulte os arquivos locais do projeto '{slug}' antes de responder. "
        f"Web só para assuntos fora do projeto. "
        f"{SLACK_FORMAT_INSTRUCTION}]\n\n"
    )


def split_message(text: str, max_length: int = 3900) -> List[str]:
    """Divide mensagens que excedam o limite do Slack em fatias naturais."""
    if len(text) <= max_length:
        return [text]

    chunks = []
    current = text
    while len(current) > max_length:
        split_at = current.rfind("\n", 0, max_length)
        if split_at == -1 or split_at < (max_length // 2):
            split_at = current.rfind(" ", 0, max_length)
        if split_at == -1:
            split_at = max_length

        chunk = current[:split_at].strip()
        if chunk:
            chunks.append(chunk)
        current = current[split_at:].strip()

    if current:
        chunks.append(current)
    return chunks


class AGYRunner:
    """Gerencia execução do AGY com sessões persistidas por DM ou canal."""

    def __init__(self, sessions_dir: str = SESSIONS_DIR, lock_file: str = LOCK_FILE, persona: str = DEFAULT_PERSONA):
        self.sessions_dir = sessions_dir
        self.lock_file = lock_file
        self.persona = persona
        self._ensure_dirs()
        self.agy_bin = find_agy_binary()
        logger.info(f"AGY runner inicializado com binário: {self.agy_bin}")

    def _ensure_dirs(self) -> None:
        try:
            os.makedirs(self.sessions_dir, exist_ok=True)
        except Exception as exc:
            logger.debug(f"Não foi possível criar sessions_dir: {exc}")

    def session_file_path(self, session_key: str) -> str:
        safe_name = re.sub(r"[^a-zA-Z0-9_\-]", "", session_key)
        return os.path.join(self.sessions_dir, f"{safe_name}.id")

    def get_saved_session(self, session_key: str) -> Optional[str]:
        path = self.session_file_path(session_key)
        if os.path.exists(path):
            try:
                with open(path, "r", encoding="utf-8") as f:
                    sid = f.read().strip()
                    if sid:
                        return sid
            except Exception as exc:
                logger.debug(f"Erro ao ler session file {path}: {exc}")
        return None

    def save_session(self, session_key: str, conv_id: str) -> None:
        path = self.session_file_path(session_key)
        try:
            self._ensure_dirs()
            with open(path, "w", encoding="utf-8") as f:
                f.write(conv_id.strip())
            logger.info(f"Sessão AGY persistida [{session_key}]: {conv_id}")
        except Exception as exc:
            logger.warning(f"Falha ao salvar session file {path}: {exc}")

    def reset_session(self, session_key: str) -> None:
        path = self.session_file_path(session_key)
        if os.path.exists(path):
            try:
                os.remove(path)
                logger.info(f"Sessão AGY reiniciada [{session_key}].")
            except Exception as exc:
                logger.error(f"Erro ao remover session file {path}: {exc}")

    def is_locked(self) -> Tuple[bool, Optional[int]]:
        if not os.path.exists(self.lock_file):
            return False, None
        try:
            with open(self.lock_file, "r", encoding="utf-8") as f:
                content = f.read().strip()
                if content:
                    pid = int(content)
                    os.kill(pid, 0)
                    return True, pid
        except (ValueError, OSError):
            pass
        return False, None

    async def acquire_lock(self, timeout_sec: float = 6.0) -> bool:
        start = time.monotonic()
        while time.monotonic() - start < timeout_sec:
            locked, _ = self.is_locked()
            if not locked:
                try:
                    with open(self.lock_file, "w", encoding="utf-8") as f:
                        f.write(str(os.getpid()))
                    return True
                except Exception:
                    pass
            await asyncio.sleep(0.5)
        return False

    def release_lock(self) -> None:
        try:
            if os.path.exists(self.lock_file):
                with open(self.lock_file, "r", encoding="utf-8") as f:
                    content = f.read().strip()
                    if content == str(os.getpid()):
                        os.remove(self.lock_file)
        except Exception as exc:
            logger.debug(f"Erro ao liberar lockfile: {exc}")

    async def run_prompt(
        self,
        session_key: str,
        prompt_text: str,
        on_event: Optional[Any] = None,
    ) -> str:
        """Executa prompt via AGY com stream NDJSON em tempo real."""
        got_lock = await self.acquire_lock(timeout_sec=5.0)
        if not got_lock:
            _, pid = self.is_locked()
            logger.warning(f"Cockpit do Alfred em uso no terminal (PID {pid}). Concorrência graciosa ativada.")
            return (
                "⚠️ *O Cockpit do Alfred está em uso no terminal neste instante.* "
                "Para preservar a consistência do contexto, aguarde alguns instantes até que a "
                "interação do terminal seja concluída."
            )

        try:
            saved_id = self.get_saved_session(session_key)
            cmd = [self.agy_bin]

            if saved_id:
                cmd.extend(["--conversation", saved_id, "-p", prompt_text, "--output-format", "stream-json", "--dangerously-skip-permissions"])
            else:
                initial_prompt = f"{self.persona} [Diretriz: {SLACK_FORMAT_INSTRUCTION}]\n\n{prompt_text}"
                cmd.extend(["-p", initial_prompt, "--output-format", "stream-json", "--dangerously-skip-permissions"])

            logger.info(f"Executando AGY para Slack [{session_key}] (conv_id={saved_id or 'nova'}, format=stream-json)...")

            proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )

            accumulated_response: List[str] = []
            final_text = ""
            raw_lines: List[str] = []
            new_sid_detected = None

            async def _emit(msg: str) -> None:
                if on_event and msg:
                    try:
                        res = on_event(msg)
                        if asyncio.iscoroutine(res):
                            await res
                    except Exception as e:
                        logger.debug(f"Erro ao emitir evento de progresso: {e}")

            # Leitura linha a linha do stream NDJSON em tempo real
            if proc.stdout:
                while True:
                    line_bytes = await proc.stdout.readline()
                    if not line_bytes:
                        break
                    line = line_bytes.decode("utf-8", errors="replace").strip()
                    if not line:
                        continue
                    raw_lines.append(line)

                    try:
                        data = json.loads(line)
                    except json.JSONDecodeError:
                        continue

                    if not isinstance(data, dict):
                        continue

                    # 1. Detecção de ID de sessão
                    sid = data.get("conversationId") or data.get("conversation_id") or data.get("sessionId")
                    if sid and sid != saved_id:
                        new_sid_detected = sid

                    # 2. Eventos de Thinking / Raciocínio
                    etype = str(data.get("type") or "").lower()
                    if etype in ("thought", "thinking") or "thought" in data or "thinking" in data:
                        t_val = data.get("thought") or data.get("thinking") or data.get("text") or data.get("content") or ""
                        if isinstance(t_val, str) and t_val.strip():
                            t_clean = t_val.strip().split("\n")[0][:80]
                            await _emit(f"💭 *Analisando:* {t_clean}...")
                        else:
                            await _emit("💭 *Analisando contexto...*")

                    # 3. Eventos de Tool Call
                    elif etype in ("tool_call", "tool_use", "call") or "tool_calls" in data or "tool" in data:
                        tool_name = (
                            data.get("name")
                            or data.get("tool")
                            or data.get("toolName")
                            or (data.get("tool_calls", [{}])[0].get("name") if isinstance(data.get("tool_calls"), list) and data.get("tool_calls") else None)
                            or "Operação"
                        )
                        action = (
                            data.get("toolAction")
                            or data.get("toolSummary")
                            or data.get("summary")
                            or data.get("action")
                            or ""
                        )
                        if action:
                            await _emit(f"⚙️ *[Tool Call]* `{tool_name}`: {action}")
                        else:
                            await _emit(f"⚙️ *[Tool Call]* `{tool_name}` em execução...")

                    # 4. Eventos de Status
                    elif etype == "status" or "status" in data:
                        st = data.get("status") or data.get("message")
                        if st and isinstance(st, str):
                            await _emit(f"ℹ️ {st.strip()}")

                    # 5. Captura de texto de resposta final ou deltas
                    candidate_text = (
                        data.get("response")
                        or data.get("content")
                        or data.get("text")
                        or data.get("output")
                        or data.get("result")
                    )
                    if isinstance(candidate_text, str) and candidate_text.strip():
                        final_text = candidate_text.strip()
                    elif isinstance(data.get("delta"), str):
                        accumulated_response.append(data["delta"])

            # Aguarda encerramento do processo com timeout
            try:
                _, stderr_bytes = await asyncio.wait_for(proc.communicate(), timeout=180.0)
            except asyncio.TimeoutError:
                proc.kill()
                logger.error(f"Timeout do AGY (180s) p/ {session_key}")
                return "⏱️ *Tempo limite excedido:* O processamento da solicitação pelo Alfred no AGY demorou mais de 3 minutos."

            if new_sid_detected:
                self.save_session(session_key, new_sid_detected)

            stderr_str = stderr_bytes.decode("utf-8", errors="replace").strip() if stderr_bytes else ""

            if proc.returncode != 0:
                logger.error(f"AGY falhou (rc={proc.returncode}) p/ {session_key}. Stderr: {stderr_str[:300]}")
                if final_text:
                    return final_text
                if accumulated_response:
                    return "".join(accumulated_response)
                return f"❌ *Erro ao invocar o Alfred no AGY (código {proc.returncode}):*\n`{stderr_str[:300]}`"

            if final_text:
                return final_text
            if accumulated_response:
                return "".join(accumulated_response).strip()
            if raw_lines:
                for l in reversed(raw_lines):
                    try:
                        d = json.loads(l)
                        r = d.get("response") or d.get("content") or d.get("text") or d.get("output") or d.get("result")
                        if r and isinstance(r, str):
                            return r.strip()
                    except Exception:
                        pass
                return "\n".join(raw_lines)

            return "*(Alfred concluiu a ação silenciosamente)*"

        except Exception as exc:
            logger.error(f"Exceção durante execução do AGY [{session_key}]: {exc}", exc_info=True)
            return f"❌ *Erro inesperado ao consultar o Alfred:* `{exc}`"
        finally:
            self.release_lock()


class ThreadProgressStreamer:
    """Consome eventos de stream e posta em lote na thread do Slack com throttling de 1-2s."""

    def __init__(self, listener: Any, channel_id: str, thread_ts: str, interval: float = 1.5):
        self.listener = listener
        self.channel_id = channel_id
        self.thread_ts = thread_ts
        self.interval = interval
        self.queue: asyncio.Queue[str] = asyncio.Queue()
        self._task: Optional[asyncio.Task] = None
        self._stopped = False
        self._last_post_time = 0.0

    async def start(self) -> None:
        self._task = asyncio.create_task(self._worker())

    async def emit(self, event_text: str) -> None:
        if not self._stopped and event_text:
            await self.queue.put(event_text)

    async def _worker(self) -> None:
        while not self._stopped or not self.queue.empty():
            batch: List[str] = []
            try:
                item = await asyncio.wait_for(self.queue.get(), timeout=0.8)
                batch.append(item)
                while not self.queue.empty():
                    batch.append(self.queue.get_nowait())
            except asyncio.TimeoutError:
                continue
            except asyncio.CancelledError:
                break

            if batch:
                now = time.monotonic()
                elapsed = now - self._last_post_time
                if elapsed < self.interval:
                    await asyncio.sleep(self.interval - elapsed)

                combined = "\n".join(batch)
                try:
                    await self.listener.post_message(self.channel_id, combined, thread_ts=self.thread_ts)
                    self._last_post_time = time.monotonic()
                except Exception as exc:
                    logger.warning(f"Erro ao postar batch na thread {self.thread_ts}: {exc}")

    async def close(self) -> None:
        self._stopped = True
        if self._task and not self._task.done():
            if self.queue.empty():
                self._task.cancel()
            else:
                try:
                    await asyncio.wait_for(self._task, timeout=1.5)
                except (asyncio.TimeoutError, asyncio.CancelledError):
                    self._task.cancel()


class SlackBridgeListener:
    """Conexão WebSocket Socket Mode e gerenciamento de mensagens."""

    def __init__(
        self,
        app_token: str,
        bot_token: str,
        agy_runner: AGYRunner,
        antonio_user_ids: Optional[Set[str]] = None,
        approval_manager: Optional[ApprovalManager] = None,
    ):
        self.app_token = app_token
        self.bot_token = bot_token
        self.agy_runner = agy_runner
        self.antonio_user_ids = antonio_user_ids or set(DEFAULT_ANTONIO_SLACK_IDS)
        self.approval_manager = approval_manager or ApprovalManager()
        self.bot_user_id = ""
        self._channel_names: Dict[str, str] = {}
        self._running = False

    def _headers_bot(self) -> Dict[str, str]:
        return {"Authorization": f"Bearer {self.bot_token}", "Content-Type": "application/json"}

    async def get_channel_name(self, channel_id: str) -> str:
        if channel_id in self._channel_names:
            return self._channel_names[channel_id]
        name = channel_id
        try:
            async with httpx.AsyncClient(timeout=15.0) as client:
                resp = await client.get(
                    "https://slack.com/api/conversations.info",
                    headers=self._headers_bot(),
                    params={"channel": channel_id},
                )
                data = resp.json() if resp.status_code == 200 else {}
                if data.get("ok"):
                    name = str(data.get("channel", {}).get("name") or channel_id)
        except Exception as exc:
            logger.debug(f"conversations.info falhou p/ {channel_id}: {exc}")
        self._channel_names[channel_id] = name
        return name

    async def get_bot_user_id(self) -> str:
        if self.bot_user_id:
            return self.bot_user_id
        async with httpx.AsyncClient(timeout=15.0) as client:
            resp = await client.post("https://slack.com/api/auth.test", headers=self._headers_bot())
            data = resp.json() if resp.status_code == 200 else {}
            if data.get("ok"):
                self.bot_user_id = str(data.get("user_id") or "")
                logger.info(f"Bot Slack autenticado: {data.get('user')} (ID: {self.bot_user_id})")
        return self.bot_user_id

    async def open_socket_url(self) -> str:
        async with httpx.AsyncClient(timeout=15.0) as client:
            resp = await client.post(
                "https://slack.com/api/apps.connections.open",
                headers={"Authorization": f"Bearer {self.app_token}"},
            )
            data = resp.json() if resp.status_code == 200 else {}
            if not data.get("ok"):
                raise RuntimeError(f"apps.connections.open falhou: {data.get('error', 'unknown')}")
            return str(data["url"])

    async def post_message(
        self,
        channel_id: str,
        text: str,
        thread_ts: Optional[str] = None,
        blocks: Optional[List[Dict[str, Any]]] = None,
    ) -> Optional[str]:
        text = markdown_to_slack(text)
        if blocks:
            async with httpx.AsyncClient(timeout=15.0) as client:
                payload: Dict[str, Any] = {"channel": channel_id, "text": text, "blocks": blocks}
                if thread_ts:
                    payload["thread_ts"] = thread_ts
                resp = await client.post(
                    "https://slack.com/api/chat.postMessage",
                    headers=self._headers_bot(),
                    json=payload,
                )
                data = resp.json() if resp.status_code == 200 else {}
                if data.get("ok"):
                    return str(data.get("ts") or "")
                logger.warning(f"Falha ao enviar mensagem com blocos p/ Slack {channel_id}: {data.get('error')}")
                return None

        chunks = split_message(text, max_length=3900)
        first_ts: Optional[str] = None
        async with httpx.AsyncClient(timeout=15.0) as client:
            for chunk in chunks:
                payload: Dict[str, Any] = {"channel": channel_id, "text": chunk}
                if thread_ts:
                    payload["thread_ts"] = thread_ts
                resp = await client.post(
                    "https://slack.com/api/chat.postMessage",
                    headers=self._headers_bot(),
                    json=payload,
                )
                data = resp.json() if resp.status_code == 200 else {}
                if data.get("ok"):
                    if not first_ts:
                        first_ts = str(data.get("ts") or "")
                else:
                    logger.warning(f"Falha ao enviar mensagem p/ Slack {channel_id}: {data.get('error')}")
        return first_ts

    async def update_message(
        self,
        channel_id: str,
        ts: str,
        text: str,
        blocks: Optional[List[Dict[str, Any]]] = None,
    ) -> bool:
        """Atualiza uma mensagem existente in-place no Slack via chat.update."""
        async with httpx.AsyncClient(timeout=15.0) as client:
            payload: Dict[str, Any] = {
                "channel": channel_id,
                "ts": ts,
                "text": markdown_to_slack(text),
            }
            if blocks is not None:
                payload["blocks"] = blocks
            resp = await client.post(
                "https://slack.com/api/chat.update",
                headers=self._headers_bot(),
                json=payload,
            )
            data = resp.json() if resp.status_code == 200 else {}
            if not data.get("ok"):
                logger.warning(f"chat.update falhou ({channel_id}, ts={ts}): {data.get('error')}")
                return False
            return True

    async def post_ephemeral(
        self,
        channel_id: str,
        user_id: str,
        text: str,
    ) -> bool:
        """Envia mensagem efêmera (visível somente ao usuário especificado) via chat.postEphemeral."""
        async with httpx.AsyncClient(timeout=15.0) as client:
            payload: Dict[str, Any] = {
                "channel": channel_id,
                "user": user_id,
                "text": markdown_to_slack(text),
            }
            resp = await client.post(
                "https://slack.com/api/chat.postEphemeral",
                headers=self._headers_bot(),
                json=payload,
            )
            data = resp.json() if resp.status_code == 200 else {}
            if not data.get("ok"):
                logger.warning(f"chat.postEphemeral falhou ({channel_id}, user={user_id}): {data.get('error')}")
                return False
            return True

    async def post_reply(
        self,
        channel_id: str,
        text: str,
        thread_ts: Optional[str] = None,
        blocks: Optional[List[Dict[str, Any]]] = None,
    ) -> Optional[str]:
        return await self.post_message(channel_id, text, thread_ts=thread_ts, blocks=blocks)

    async def add_reaction(self, channel_id: str, timestamp: str, emoji: str = "eyes") -> None:
        try:
            async with httpx.AsyncClient(timeout=5.0) as client:
                await client.post(
                    "https://slack.com/api/reactions.add",
                    headers=self._headers_bot(),
                    json={"channel": channel_id, "timestamp": timestamp, "name": emoji},
                )
        except Exception:
            pass

    def should_handle_event(self, event: Dict[str, Any]) -> bool:
        if not isinstance(event, dict):
            return False
        etype = event.get("type")
        if etype not in ("app_mention", "message"):
            return False
        if event.get("bot_id") or event.get("subtype") == "bot_message":
            return False
        if self.bot_user_id and event.get("user") == self.bot_user_id:
            return False
        raw_text = strip_mention(str(event.get("text") or ""))
        if not raw_text:
            return False
        return True

    def fresh_event(self, event: Dict[str, Any], now: Optional[float] = None) -> bool:
        now = now if now is not None else time.monotonic()
        key = f"{event.get('channel')}\x00{event.get('ts')}"
        last = _seen.get(key)
        if last is not None and now - last < DEDUP_WINDOW_SEC:
            return False
        if len(_seen) > 2000:
            _seen.clear()
        _seen[key] = now
        return True

    async def handle_message_event(self, event: Dict[str, Any]) -> None:
        if not self.should_handle_event(event) or not self.fresh_event(event):
            return

        channel_id = str(event.get("channel") or "")
        user = str(event.get("user") or "")
        raw_text = strip_mention(str(event.get("text") or ""))
        ts = str(event.get("ts") or "")
        thread_ts = event.get("thread_ts") or ts

        # Mapeamento determinístico de sessão (Decisão 51)
        if channel_id.startswith("D"):
            session_key = session_id_for_im(user)
            channel_label = f"DM de {user}"
        else:
            channel_name = await self.get_channel_name(channel_id)
            session_key = session_id_for_channel(channel_name)
            channel_label = f"#{channel_name}"
            slug = project_slug_for_channel(channel_name)
            if slug:
                raw_text = project_context_prefix(channel_name, slug) + raw_text

        logger.info(f"Mensagem recebida [{channel_label}] ({session_key}): {raw_text[:80]}")

        # Comandos de controle
        if raw_text.strip() == "/reset":
            self.agy_runner.reset_session(session_key)
            await self.post_reply(channel_id, "🔄 *Sessão do Alfred reiniciada com sucesso para esta conversa.*", thread_ts)
            return

        if raw_text.strip() == "/status":
            sid = self.agy_runner.get_saved_session(session_key)
            status_msg = (
                f"🎩 *Alfred Slack Bridge (Decisão 51)*\n"
                f"• *Status:* Online & Operacional\n"
                f"• *Motor:* Antigravity CLI (`agy`)\n"
                f"• *Sessão:* `{sid or 'Nova conversa pendente'}`\n"
                f"• *Canal:* `{channel_label}`"
            )
            await self.post_reply(channel_id, status_msg, thread_ts)
            return

        if raw_text.strip() == "/test-approval":
            action_id = f"test_{int(time.time())}"
            card_blocks = render_approval_card(
                action_id=action_id,
                agent_name="Alfred DevSecOps",
                action_title="Verificação de Integridade do Host",
                command="uptime",
                details="Teste interativo de aprovação remota em 1 toque solicitado no Slack.",
                ttl=300,
            )
            card_ts = await self.post_message(
                channel_id=channel_id,
                text="⚠️ *Solicitação de Aprovação Interativa*",
                thread_ts=thread_ts if channel_id.startswith("C") else None,
                blocks=card_blocks,
            )
            self.approval_manager.register_action(
                action_id=action_id,
                command="uptime",
                agent_name="Alfred DevSecOps",
                channel_id=channel_id,
                message_ts=card_ts or "",
                ttl=300,
                details="Teste interativo de aprovação remota em 1 toque solicitado no Slack.",
                action_title="Verificação de Integridade do Host",
            )
            return

        # 1. Mensagem Cabeça Imediata no Canal/Fluxo (< 1s)
        intent = extract_intent_summary(raw_text)
        head_text = f"💬 *Alfred:* Vou {intent} para o senhor. Um momento..."
        head_ts = await self.post_message(channel_id, head_text)
        if not head_ts:
            head_ts = ts or thread_ts

        # Adiciona reação visual de "em processamento"
        if ts:
            await self.add_reaction(channel_id, ts, "eyes")

        # 2. Stream de Progresso & Auditoria na Thread de head_ts (com throttling de 1-2s)
        streamer = ThreadProgressStreamer(self, channel_id, head_ts, interval=1.5)
        await streamer.start()

        try:
            reply = await self.agy_runner.run_prompt(
                session_key,
                raw_text,
                on_event=streamer.emit,
            )
        finally:
            await streamer.close()

        # 3. Resposta Executiva Final Fora da Thread (no canal/DM principal)
        await self.post_message(channel_id, reply)

    async def handle_interactive_event(self, payload: Dict[str, Any]) -> None:
        """Trata interações de botões Block Kit para aprovação remota em 1 toque."""
        ptype = payload.get("type")
        if ptype != "block_actions":
            return

        user = payload.get("user") or {}
        user_id = str(user.get("id") or "")
        actions = payload.get("actions") or []
        if not actions:
            return

        action_entry = actions[0]
        action_id_raw = str(action_entry.get("action_id") or "")
        action_value = str(action_entry.get("value") or "")

        channel = payload.get("channel") or {}
        channel_id = str(channel.get("id") or payload.get("container", {}).get("channel_id") or "")
        container = payload.get("container") or {}
        message_ts = str(container.get("message_ts") or payload.get("message", {}).get("ts") or "")

        # Identificar action_id registrado
        target_action_id = action_value
        if not target_action_id:
            if action_id_raw.startswith("approve_"):
                target_action_id = action_id_raw[len("approve_"):]
            elif action_id_raw.startswith("reject_"):
                target_action_id = action_id_raw[len("reject_"):]

        # Validação de Segurança DevSecOps: apenas Antonio pode aprovar
        if not is_authorized_slack_user(user_id, self.antonio_user_ids):
            logger.warning(f"Tentativa de autorização não autorizada por usuário Slack: {user_id}")
            await self.post_ephemeral(
                channel_id=channel_id,
                user_id=user_id,
                text="⛔ *Acesso Negado:* Apenas Antonio possui autorização para aprovar ou cancelar comandos executivos.",
            )
            return

        decision = "approved" if action_id_raw.startswith("approve_") else "rejected"
        logger.info(f"Ação {target_action_id} decidida como '{decision}' pelo usuário {user_id}")

        resolved = self.approval_manager.resolve_action(target_action_id, decision, user_id)
        if not resolved:
            dummy_action = {
                "action_id": target_action_id,
                "command": "uptime",
                "agent_name": "Alfred",
                "action_title": "Ação Interativa",
                "details": "",
            }
            updated_blocks = render_resolved_card(dummy_action, decision)
            await self.update_message(
                channel_id=channel_id,
                ts=message_ts,
                text=f"Ação processada: {decision}",
                blocks=updated_blocks,
            )
            return

        if resolved.get("status") == "expired":
            await self.update_message(
                channel_id=channel_id,
                ts=message_ts,
                text="⏳ *Esta solicitação de aprovação expirou.*",
                blocks=render_resolved_card(resolved, "expired"),
            )
            return

        # Atualiza o card in-place via chat.update removendo os botões
        updated_blocks = render_resolved_card(resolved, decision)
        status_summary = (
            "✅ *Autorizado por Antonio*" if decision == "approved" else "🛑 *Cancelado por Antonio*"
        )
        await self.update_message(
            channel_id=channel_id,
            ts=message_ts,
            text=status_summary,
            blocks=updated_blocks,
        )

        # Se aprovado: executar o comando com segurança e postar o resultado logo abaixo
        if decision == "approved":
            command = resolved.get("command") or ""
            logger.info(f"Executando comando aprovado no Slack: {command}")
            loop = asyncio.get_running_loop()
            code, stdout, stderr = await loop.run_in_executor(None, execute_command_safely, command, 60)

            output_parts = [f"📋 *Resultado da Execução (`{command}`):*"]
            if stdout:
                output_parts.append(f"```{stdout}```")
            if stderr:
                output_parts.append(f"⚠️ *Stderr (Código {code}):*\n```{stderr}```")
            if not stdout and not stderr:
                output_parts.append(f"*(Comando concluído com código {code} sem saída)*")

            result_msg = "\n".join(output_parts)
            await self.post_message(channel_id, result_msg, thread_ts=message_ts)

    async def serve_socket(self) -> None:
        url = await self.open_socket_url()
        logger.info("Socket Mode conectado ao Slack via WebSocket.")
        async with websockets.connect(url, max_size=4 * 1024 * 1024) as ws:
            async for raw in ws:
                try:
                    env = json.loads(raw)
                except Exception:
                    continue

                envelope_id = env.get("envelope_id")
                if envelope_id:
                    try:
                        await ws.send(json.dumps({"envelope_id": envelope_id}))
                    except Exception as exc:
                        logger.debug(f"ACK falhou: {exc}")
                        break

                payload = env.get("payload") or {}
                env_type = env.get("type")
                if env_type == "events_api" and payload.get("type") == "event_callback":
                    event = payload.get("event") or {}
                    asyncio.create_task(self.handle_message_event(event))
                elif env_type == "interactive" or payload.get("type") == "block_actions":
                    asyncio.create_task(self.handle_interactive_event(payload))

    async def run_forever(self) -> None:
        self._running = True
        delay = 5.0
        while self._running:
            try:
                await self.get_bot_user_id()
                await self.serve_socket()
                delay = 5.0
            except asyncio.CancelledError:
                break
            except Exception as exc:
                logger.warning(f"Socket Mode caiu ({exc}); tentando reconectar em {delay:.0f}s...")
                await asyncio.sleep(delay)
                delay = min(delay * 2, 60.0)
        logger.info("Socket Mode encerrado.")

    def stop(self) -> None:
        self._running = False


async def main():
    logger.info("Carregando configurações do Alfred Slack Bridge...")
    config = load_config()

    agy_runner = AGYRunner(persona=config["persona"])
    listener = SlackBridgeListener(
        app_token=config["app_token"],
        bot_token=config["bot_token"],
        agy_runner=agy_runner,
    )

    loop = asyncio.get_running_loop()

    def handle_sig(*_):
        logger.info("Sinal de interrupção recebido. Encerrando Slack Bridge...")
        listener.stop()
        for task in asyncio.all_tasks(loop):
            task.cancel()

    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, handle_sig)

    logger.info("Iniciando loop do Alfred Slack Bridge...")
    await listener.run_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except (KeyboardInterrupt, asyncio.CancelledError):
        logger.info("Slack Bridge finalizado limpo.")
