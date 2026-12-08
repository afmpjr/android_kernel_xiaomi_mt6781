#!/usr/bin/env python3
"""Alfred Telegram Bridge (Decisão 51)
Ponte resiliente e desacoplada entre o Telegram e o Claude Code (API da Anthropic).
Executa polling do Telegram e canaliza mensagens de Antonio para uma sessão persistida do Alfred.
"""

import os
import sys
import time
import json
import logging
import signal
import urllib.request
import urllib.parse
import urllib.error
import queue
import threading
from typing import Optional, List

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import alfred_claude_engine as claude_engine  # noqa: E402
from approval_core import ApprovalGate, render_approval_keyboard  # noqa: E402

# Configurações de Caminhos e Defaults
CONFIG_FILE = os.path.expanduser("~/.config/alfred/telegram.env")
SESSION_FILE_DEFAULT = os.path.expanduser("~/.config/alfred/telegram_claude_session.id")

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
    session_file = config.get("CLAUDE_SESSION_FILE") or SESSION_FILE_DEFAULT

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
    }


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
            if e.code == 400 and "can't parse entities" in err_body:
                logger.warning(f"Markdown rejeitado em {method}; reenviando como texto puro.")
                return None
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


class TelegramBridgeDaemon:
    def __init__(self):
        self.config = load_config()
        self.tg = TelegramAPI(self.config["bot_token"])
        self.engine = claude_engine.ClaudeEngine()
        self.session_file = self.config["session_file"]
        self.allowed_chat_id = self.config["allowed_chat_id"]
        self.gate = ApprovalGate(ttl=claude_engine.APPROVAL_TTL_SEC)
        self.inbox = queue.Queue()
        self.running = True
        self.start_time = time.time()

    def handle_command(self, text: str) -> Optional[str]:
        cmd = text.strip().lower()
        if cmd == "/start":
            return (
                "🎩 *Alfred Online via Claude*\n\n"
                "Sessão persistida ativa, com acesso ao servidor (ações destrutivas pedem aprovação).\n"
                "Comandos úteis:\n"
                "• `/status` - Verifica status do serviço e sessão atual\n"
                "• `/reset` ou `/new` - Inicia uma nova conversa limpa\n\n"
                "Como posso ajudar, senhor?"
            )
        elif cmd in ("/reset", "/new"):
            claude_engine.reset_session(self.session_file)
            return "🧹 *Sessão reiniciada com sucesso!*\nA próxima mensagem iniciará um novo contexto limpo com o Alfred."
        elif cmd == "/status":
            uptime_min = int((time.time() - self.start_time) // 60)
            sid = claude_engine.read_session(self.session_file) or "Nenhuma (será iniciada no próximo comando)"
            return (
                f"📊 *Status do Alfred Telegram Bridge*\n\n"
                f"• *Status:* Operacional 🟢\n"
                f"• *PID:* `{os.getpid()}`\n"
                f"• *Uptime:* {uptime_min} minutos\n"
                f"• *Sessão:* `{sid}`\n"
                f"• *Modelo:* `{self.engine.model}`\n"
                f"• *Gasto hoje:* US$ {self.engine.spent_today():.2f} de {self.engine.per_day:.2f}\n"
                f"• *Chat Permitido:* `{self.allowed_chat_id}`"
            )
        return None

    def is_owner(self, message: dict) -> bool:
        return (message.get("chat", {}).get("id") == self.allowed_chat_id
                and message.get("from", {}).get("id") == self.allowed_chat_id)

    def ask_approval(self, command: str) -> bool:
        def send_card(action_id: str, text: str) -> bool:
            # Plain text so the command is shown exactly; the buttons go on the last part.
            body = (f"⚠️ Aprovação necessária (expira em {int(self.gate.ttl // 60)} min). "
                    f"Comando exato abaixo:\n\n{text}")
            parts = [body[i:i + 4000] for i in range(0, len(body), 4000)]
            for number, part in enumerate(parts, 1):
                data = {"chat_id": self.allowed_chat_id, "text": part}
                if number == len(parts):
                    data["reply_markup"] = render_approval_keyboard(action_id)
                if self.tg.request("sendMessage", data=data) is None:
                    return False
            return True

        return self.gate.request(command, send_card)

    def handle_callback(self, callback: dict) -> None:
        message = callback.get("message") or {}
        if not self.is_owner({"chat": message.get("chat", {}), "from": callback.get("from", {})}):
            logger.warning("Botão acionado por quem não é o dono; ignorado.")
            return
        verb, _, action_id = str(callback.get("data") or "").partition("_")
        if verb not in ("app", "rej"):
            return
        decision = "approved" if verb == "app" else "rejected"
        if self.gate.resolve(action_id, decision):
            label = "✅ Autorizado" if verb == "app" else "🛑 Cancelado"
        else:
            label = "⏳ Expirado; nada foi executado"
        self.tg.request("answerCallbackQuery", data={"callback_query_id": callback.get("id"), "text": label})
        self.tg.request("editMessageReplyMarkup", data={
            "chat_id": self.allowed_chat_id, "message_id": message.get("message_id"),
            "reply_markup": {"inline_keyboard": [[{"text": label, "callback_data": "done"}]]}})

    def _worker(self) -> None:
        # Questions run here so polling stays free to receive the approval buttons.
        while True:
            chat_id, text = self.inbox.get()
            try:
                self.process_message(chat_id, text)
            except Exception as e:
                logger.error(f"Erro ao processar mensagem: {type(e).__name__}")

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
            response = self.engine.ask(text, self.session_file, approver=self.ask_approval,
                                       channel="telegram")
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
        threading.Thread(target=self._worker, daemon=True).start()

        while self.running:
            try:
                updates = self.tg.get_updates(offset=offset, timeout=30)
                for update in updates:
                    update_id = update.get("update_id", 0)
                    offset = max(offset, update_id + 1)

                    if update.get("callback_query"):
                        self.handle_callback(update["callback_query"])
                        continue

                    message = update.get("message")
                    if not message:
                        continue

                    chat_id = message.get("chat", {}).get("id")
                    text = message.get("text")
                    if not chat_id or not text:
                        continue
                    if not self.is_owner(message):
                        logger.warning(f"Acesso não autorizado do chat_id: {chat_id}")
                        continue
                    self.inbox.put((chat_id, text))

            except Exception as e:
                logger.error(f"Erro no ciclo de polling: {e}")
                time.sleep(3)


def main():
    daemon = TelegramBridgeDaemon()
    daemon.run()


if __name__ == "__main__":
    main()
