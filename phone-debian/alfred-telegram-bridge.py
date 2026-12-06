#!/usr/bin/env python3
"""Alfred Telegram Bridge (Decisão 51)
Ponte resiliente e desacoplada entre o Telegram e o Antigravity CLI (agy).
Executa polling do Telegram e canaliza mensagens de Antonio para uma sessão persistida do Alfred.
"""

import os
import sys
import time
import json
import logging
import signal
import shutil
import urllib.request
import urllib.parse
import urllib.error
import subprocess
import threading
from typing import Optional, Tuple, List

# Configurações de Caminhos e Defaults
CONFIG_FILE = os.path.expanduser("~/.config/alfred/telegram.env")
SESSION_FILE_DEFAULT = os.path.expanduser("~/.config/alfred/telegram_agy_session.id")
AGY_BIN_FALLBACK = os.path.expanduser("~/.local/share/mise/installs/agy/latest/agy")
AGY_TIMEOUT_SEC = int(os.getenv("AGY_TIMEOUT_SEC", "360"))

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] [Alfred-Bridge] %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
logger = logging.getLogger("AlfredBridge")


def load_config() -> dict:
    config = {}
    if os.path.exists(CONFIG_FILE):
        try:
            with open(CONFIG_FILE, "r", encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if not line or line.startswith("#"):
                        continue
                    if "=" in line:
                        k, v = line.split("=", 1)
                        config[k.strip()] = v.strip().strip('"').strip("'")
        except Exception as e:
            logger.error(f"Erro ao ler arquivo de configuracao {CONFIG_FILE}: {e}")

    # Fallbacks com variaveis de ambiente se disponiveis
    bot_token = config.get("TELEGRAM_BOT_TOKEN") or os.getenv("TELEGRAM_BOT_TOKEN") or os.getenv("MENU_BOT_TOKEN")
    allowed_chat_id = config.get("ALLOWED_CHAT_ID") or os.getenv("ALLOWED_CHAT_ID") or os.getenv("MENU_OWNER_ID")
    session_file = config.get("AGY_SESSION_FILE") or SESSION_FILE_DEFAULT
    persona = config.get("AGY_PERSONA", "/alfred")

    if not bot_token:
        logger.critical("TELEGRAM_BOT_TOKEN nao configurado!")
        sys.exit(1)
    if not allowed_chat_id:
        logger.critical("ALLOWED_CHAT_ID nao configurado!")
        sys.exit(1)

    try:
        allowed_chat_id_int = int(allowed_chat_id)
    except ValueError:
        logger.critical(f"ALLOWED_CHAT_ID invalido: {allowed_chat_id}")
        sys.exit(1)

    return {
        "bot_token": bot_token,
        "allowed_chat_id": allowed_chat_id_int,
        "session_file": session_file,
        "persona": persona,
    }


def find_agy_binary() -> str:
    path = shutil.which("agy")
    if path and os.path.exists(path):
        return path
    if os.path.exists(AGY_BIN_FALLBACK):
        return AGY_BIN_FALLBACK
    raise FileNotFoundError("Binario 'agy' nao encontrado no PATH nem no fallback.")


class TelegramAPI:
    def __init__(self, token: str):
        self.base_url = f"https://api.telegram.org/bot{token}"

    def request(self, method: str, params: Optional[dict] = None, data: Optional[dict] = None) -> Optional[dict]:
        url = f"{self.base_url}/{method}"
        if params:
            url += "?" + urllib.parse.urlencode(params)

        req_data = None
        headers = {"User-Agent": "Alfred-Telegram-Bridge/1.0"}
        if data is not None:
            req_data = json.dumps(data).encode("utf-8")
            headers["Content-Type"] = "application/json"

        req = urllib.request.Request(url, data=req_data, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=45) as resp:
                resp_json = json.loads(resp.read().decode("utf-8"))
                if resp_json.get("ok"):
                    return resp_json.get("result")
                logger.error(f"Telegram API erro em {method}: {resp_json}")
                return None
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="replace")
            logger.error(f"HTTPError {e.code} ao chamar {method}: {err_body}")
            return None
        except Exception as e:
            logger.warning(f"Excecao de rede ao chamar {method}: {e}")
            return None

    def get_updates(self, offset: int, timeout: int = 30) -> list:
        res = self.request("getUpdates", params={"offset": offset, "timeout": timeout})
        return res if isinstance(res, list) else []

    def send_chat_action(self, chat_id: int, action: str = "typing") -> None:
        self.request("sendChatAction", data={"chat_id": chat_id, "action": action})

    def send_message(self, chat_id: int, text: str, parse_mode: Optional[str] = "Markdown") -> None:
        # Se ultrapassar 4000 caracteres, dividir em fatias
        chunks = self.split_message(text, max_length=4000)
        for chunk in chunks:
            self._send_chunk(chat_id, chunk, parse_mode=parse_mode)

    def _send_chunk(self, chat_id: int, chunk: str, parse_mode: Optional[str] = "Markdown") -> Optional[int]:
        payload = {"chat_id": chat_id, "text": chunk}
        if parse_mode:
            payload["parse_mode"] = parse_mode

        result = self.request("sendMessage", data=payload)
        if result is None and parse_mode:
            # Fallback sem parse_mode caso markdown tenha erro de escape
            payload.pop("parse_mode", None)
            result = self.request("sendMessage", data=payload)
        if isinstance(result, dict):
            return result.get("message_id")
        return None

    def send_ack(self, chat_id: int, text: str) -> Optional[int]:
        return self._send_chunk(chat_id, text, parse_mode="Markdown")

    def edit_or_send(self, chat_id: int, ack_msg_id: Optional[int], text: str, parse_mode: Optional[str] = "Markdown") -> None:
        chunks = self.split_message(text, max_length=4000)
        if not chunks:
            return
        if ack_msg_id is not None:
            payload = {"chat_id": chat_id, "message_id": ack_msg_id, "text": chunks[0]}
            if parse_mode:
                payload["parse_mode"] = parse_mode
            edited = self.request("editMessageText", data=payload)
            if edited is None and parse_mode:
                payload.pop("parse_mode", None)
                edited = self.request("editMessageText", data=payload)
            if edited is not None:
                for chunk in chunks[1:]:
                    self._send_chunk(chat_id, chunk, parse_mode=parse_mode)
                return
        for chunk in chunks:
            self._send_chunk(chat_id, chunk, parse_mode=parse_mode)

    @staticmethod
    def split_message(text: str, max_length: int = 4000) -> List[str]:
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
    def __init__(self, session_file: str, persona: str):
        self.session_file = session_file
        self.persona = persona
        self.agy_bin = find_agy_binary()
        logger.info(f"AGY runner inicializado com binario: {self.agy_bin}")

    def get_saved_session(self) -> Optional[str]:
        if os.path.exists(self.session_file):
            try:
                with open(self.session_file, "r", encoding="utf-8") as f:
                    sid = f.read().strip()
                    if sid:
                        return sid
            except Exception as e:
                logger.error(f"Erro ao ler session id: {e}")
        return None

    def save_session(self, session_id: str) -> None:
        try:
            os.makedirs(os.path.dirname(self.session_file), exist_ok=True)
            with open(self.session_file, "w", encoding="utf-8") as f:
                f.write(session_id.strip())
            logger.info(f"Sessao AGY persistida: {session_id}")
        except Exception as e:
            logger.error(f"Erro ao salvar session id: {e}")

    def reset_session(self) -> None:
        if os.path.exists(self.session_file):
            try:
                os.remove(self.session_file)
                logger.info("Arquivo de sessao AGY removido.")
            except Exception as e:
                logger.error(f"Erro ao remover arquivo de sessao: {e}")

    def ask(self, prompt: str) -> str:
        session_id = self.get_saved_session()
        cmd = [self.agy_bin]

        if session_id:
            cmd.extend(["--conversation", session_id, "-p", prompt, "--output-format", "json", "--dangerously-skip-permissions"])
        else:
            initial_prompt = f"{self.persona} {prompt}"
            cmd.extend(["-p", initial_prompt, "--output-format", "json", "--dangerously-skip-permissions"])

        logger.info(f"Executando agy (sessao={session_id or 'nova'})...")

        try:
            proc = subprocess.run(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=AGY_TIMEOUT_SEC,
                check=False,
            )
            raw_stdout = proc.stdout.strip()
            raw_stderr = proc.stderr.strip()

            if proc.returncode != 0:
                logger.error(f"agy retornou codigo {proc.returncode}. Stderr: {raw_stderr}")
                if raw_stdout:
                    return f"⚠️ [Aviso do Sistema]: {raw_stdout}\n{raw_stderr}"
                return f"❌ Erro ao invocar o Alfred (AGY code {proc.returncode}):\n{raw_stderr[:500]}"

            # Tenta interpretar saída JSON para extrair resposta e session_id
            response_text = ""
            try:
                data = json.loads(raw_stdout)
                # Extração de conversation ID se presente
                new_sid = data.get("conversationId") or data.get("conversation_id") or data.get("sessionId")
                if new_sid and new_sid != session_id:
                    self.save_session(new_sid)

                response_text = (
                    data.get("response")
                    or data.get("content")
                    or data.get("text")
                    or data.get("output")
                    or data.get("result")
                    or ""
                )
                if not response_text and isinstance(data, dict):
                    # Se não houver campo padrão, verificar campos de mensagem
                    response_text = json.dumps(data, indent=2, ensure_ascii=False)
            except json.JSONDecodeError:
                # Saída em texto puro
                response_text = raw_stdout

            if not response_text:
                response_text = raw_stdout or "*(Alfred concluiu a ação silenciosamente sem saída de texto)*"

            return response_text

        except subprocess.TimeoutExpired:
            logger.error(f"Timeout ao aguardar resposta do agy ({AGY_TIMEOUT_SEC}s)")
            return f"⏱️ *Tempo limite excedido:* O processamento da solicitação pelo Alfred demorou mais de {AGY_TIMEOUT_SEC // 60} minutos."
        except Exception as e:
            logger.exception("Falha inesperada ao executar o agy")
            return f"❌ *Erro interno:* {str(e)}"


class TelegramBridgeDaemon:
    def __init__(self):
        self.config = load_config()
        self.tg = TelegramAPI(self.config["bot_token"])
        self.agy = AGYRunner(self.config["session_file"], self.config["persona"])
        self.allowed_chat_id = self.config["allowed_chat_id"]
        self.running = True
        self.start_time = time.time()

    def handle_command(self, text: str) -> Optional[str]:
        cmd = text.strip().lower()
        if cmd == "/start":
            return (
                "🎩 *Alfred Online via Antigravity (AGY)*\n\n"
                "Sessão persistida ativa e conectada ao host.\n"
                "Comandos úteis:\n"
                "• `/status` - Verifica status do serviço e sessão atual\n"
                "• `/reset` ou `/new` - Inicia uma nova conversa limpa\n\n"
                "Como posso ajudar, senhor?"
            )
        elif cmd in ("/reset", "/new"):
            self.agy.reset_session()
            return "🧹 *Sessão reiniciada com sucesso!*\nA próxima mensagem iniciará um novo contexto limpo com o Alfred."
        elif cmd == "/status":
            uptime_min = int((time.time() - self.start_time) // 60)
            sid = self.agy.get_saved_session() or "Nenhuma (será iniciada no próximo comando)"
            return (
                f"📊 *Status do Alfred Telegram Bridge*\n\n"
                f"• *Status:* Operacional 🟢\n"
                f"• *PID:* `{os.getpid()}`\n"
                f"• *Uptime:* {uptime_min} minutos\n"
                f"• *Sessão AGY:* `{sid}`\n"
                f"• *Chat Permitido:* `{self.allowed_chat_id}`"
            )
        return None

    def process_message(self, chat_id: int, text: str) -> None:
        # Segurança DevSecOps: verificar chat ID
        if chat_id != self.allowed_chat_id:
            logger.warning(f"Tentativa de acesso não autorizada do chat_id: {chat_id}")
            self.tg.send_message(
                chat_id,
                "⛔ Acesso restrito. Esta instância do Alfred é de uso privativo.",
                parse_mode=None,
            )
            return

        logger.info(f"Mensagem recebida de Antonio: {text[:60]}...")

        # Verifica se é comando do bot
        if text.startswith("/"):
            builtin_resp = self.handle_command(text)
            if builtin_resp:
                self.tg.send_message(chat_id, builtin_resp)
                return

        ack_msg_id = self.tg.send_ack(chat_id, "⏳ *Alfred:* Recebi. Analisando para o senhor...")

        # Feedback visual de digitação contínuo via thread
        stop_typing = threading.Event()

        def keep_typing():
            while not stop_typing.is_set():
                self.tg.send_chat_action(chat_id, "typing")
                stop_typing.wait(4.0)

        typing_thread = threading.Thread(target=keep_typing, daemon=True)
        typing_thread.start()

        try:
            # Invoca o AGY
            response = self.agy.ask(text)
        finally:
            stop_typing.set()

        # Edita a mensagem de recibo com a resposta (ou envia em blocos)
        self.tg.edit_or_send(chat_id, ack_msg_id, response)
        logger.info("Resposta enviada com sucesso ao Telegram.")

    def run(self):
        logger.info("Iniciando loop de polling do Telegram...")
        offset = 0

        # Tratamento de sinais para shutdown limpo
        def shutdown_handler(signum, frame):
            logger.info("Recebido sinal de parada. Encerrando daemon graciosamente...")
            self.running = False

        signal.signal(signal.SIGINT, shutdown_handler)
        signal.signal(signal.SIGTERM, shutdown_handler)

        while self.running:
            try:
                updates = self.tg.get_updates(offset=offset, timeout=30)
                for update in updates:
                    update_id = update.get("update_id", 0)
                    offset = max(offset, update_id + 1)

                    message = update.get("message")
                    if not message:
                        continue

                    chat = message.get("chat", {})
                    chat_id = chat.get("id")
                    text = message.get("text")

                    if chat_id and text:
                        self.process_message(chat_id, text)

            except Exception as e:
                logger.error(f"Erro no ciclo de polling: {e}")
                time.sleep(3)


def main():
    daemon = TelegramBridgeDaemon()
    daemon.run()


if __name__ == "__main__":
    main()
