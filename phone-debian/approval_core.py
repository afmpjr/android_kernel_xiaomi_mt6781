"""Módulo central de aprovação interativa remota em 1 toque (Alfred Approval Core).
Suporta Slack Block Kit e Telegram Inline Keyboards com gerenciamento de estado e expiração.
"""

import logging
import secrets
import subprocess
import threading
import time
from typing import Any, Dict, List, Optional, Set, Tuple

logger = logging.getLogger("AlfredApprovalCore")

DEFAULT_ANTONIO_SLACK_IDS: Set[str] = {"U0BFRHBQYLE", "U0BFRHMAQAJ"}


class ApprovalManager:
    """Gerencia o ciclo de vida e estado de ações pendentes de aprovação remota."""

    def __init__(self):
        self._actions: Dict[str, Dict[str, Any]] = {}

    def register_action(
        self,
        action_id: str,
        command: str,
        agent_name: str,
        channel_id: str = "",
        message_ts: str = "",
        ttl: int = 300,
        details: str = "",
        action_title: str = "Execução de Comando",
    ) -> Dict[str, Any]:
        """Registra uma nova ação para aprovação interativa."""
        now = time.time()
        action = {
            "action_id": action_id,
            "command": command,
            "agent_name": agent_name,
            "action_title": action_title or "Execução de Comando",
            "channel_id": str(channel_id),
            "message_ts": str(message_ts),
            "ttl": ttl,
            "details": details,
            "created_at": now,
            "expires_at": now + ttl,
            "status": "pending",
            "resolved_by": None,
            "resolved_at": None,
        }
        self._actions[action_id] = action
        return action

    def get_action(self, action_id: str) -> Optional[Dict[str, Any]]:
        """Retorna uma ação pelo ID, atualizando status para 'expired' se o TTL expirou."""
        action = self._actions.get(action_id)
        if not action:
            return None
        if action["status"] == "pending" and time.time() > action["expires_at"]:
            action["status"] = "expired"
        return action

    def resolve_action(
        self,
        action_id: str,
        decision: str,
        user_id: str,
    ) -> Optional[Dict[str, Any]]:
        """Resolve uma ação pendente ('approved' ou 'rejected').
        Retorna None se não encontrada, ou a ação com seu status atual se já finalizada/expirada.
        """
        action = self.get_action(action_id)
        if not action:
            return None
        if action["status"] == "expired":
            return action
        if action["status"] != "pending":
            return action

        action["status"] = decision
        action["resolved_by"] = str(user_id)
        action["resolved_at"] = time.time()
        return action

    def list_actions(self) -> List[Dict[str, Any]]:
        """Lista todas as ações gerenciadas."""
        return list(self._actions.values())

    def clear(self) -> None:
        """Limpa registros de ações."""
        self._actions.clear()


class ApprovalGate:
    """Blocks a tool call until its single-use button is pressed. Fails closed."""

    def __init__(self, ttl: float = 300):
        self.ttl = ttl
        self._pending: Dict[str, list] = {}
        self._lock = threading.Lock()

    def request(self, command: str, send_card) -> bool:
        """send_card(action_id, command) must return truthy once the card is shown."""
        action_id = secrets.token_hex(8)
        slot = [threading.Event(), False]
        with self._lock:
            self._pending[action_id] = slot
        try:
            if not send_card(action_id, command):
                return False
            slot[0].wait(self.ttl)
            return slot[1]
        finally:
            with self._lock:
                self._pending.pop(action_id, None)

    def resolve(self, action_id: str, decision: str) -> bool:
        with self._lock:
            slot = self._pending.pop(action_id, None)
        if not slot:
            return False
        slot[1] = decision == "approved"
        slot[0].set()
        return True


def execute_command_safely(command: str, timeout: int = 60) -> Tuple[int, str, str]:
    """Executa um comando shell no host capturando stdout e stderr com segurança."""
    try:
        proc = subprocess.run(
            command,
            shell=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip()
    except subprocess.TimeoutExpired:
        return -1, "", f"Timeout de {timeout}s excedido durante a execução."
    except Exception as exc:
        return -1, "", str(exc)


def render_approval_card(
    action_id: str,
    agent_name: str,
    action_title: str,
    command: str,
    details: str = "",
    ttl: int = 300,
) -> list:
    """Gera blocos Block Kit para solicitação de aprovação interativa em 1 toque no Slack."""
    header_text = f"⚠️ *Solicitação de Aprovação - [{agent_name}]*\n*{action_title}*"
    body_text = f"*Comando / Ação:*\n```{command}```"
    if details:
        body_text += f"\n*Detalhes:* {details}"
    body_text += f"\n⏳ *Expira em:* {ttl}s"

    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": header_text,
            },
        },
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": body_text,
            },
        },
        {
            "type": "actions",
            "block_id": f"actions_{action_id}",
            "elements": [
                {
                    "type": "button",
                    "text": {
                        "type": "plain_text",
                        "text": "✅ Autorizar Execução",
                        "emoji": True,
                    },
                    "style": "primary",
                    "action_id": f"approve_{action_id}",
                    "value": action_id,
                },
                {
                    "type": "button",
                    "text": {
                        "type": "plain_text",
                        "text": "🛑 Cancelar",
                        "emoji": True,
                    },
                    "style": "danger",
                    "action_id": f"reject_{action_id}",
                    "value": action_id,
                },
            ],
        },
    ]


def render_resolved_card(
    action: Dict[str, Any],
    decision: str,
    resolver_name: str = "Antonio",
) -> list:
    """Gera os blocos do card após resolução no Slack, removendo os botões de ação."""
    agent_name = action.get("agent_name", "Alfred")
    action_title = action.get("action_title") or "Execução de Comando"
    command = action.get("command", "")
    details = action.get("details", "")

    now_str = time.strftime("%d/%m/%Y às %H:%M:%S")
    if decision == "approved":
        status_banner = f"✅ *Autorizado por {resolver_name} em {now_str}*"
    elif decision == "rejected":
        status_banner = f"🛑 *Cancelado por {resolver_name} em {now_str}*"
    else:
        status_banner = f"⏳ *Expirado em {now_str}*"

    card_text = f"⚠️ *Solicitação de Aprovação - [{agent_name}]*\n*{action_title}*\n\n{status_banner}"
    body_text = f"*Comando / Ação:*\n```{command}```"
    if details:
        body_text += f"\n*Detalhes:* {details}"

    return [
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": card_text,
            },
        },
        {
            "type": "section",
            "text": {
                "type": "mrkdwn",
                "text": body_text,
            },
        },
    ]


def render_approval_keyboard(action_id: str) -> dict:
    """Gera Inline Keyboard com botões de autorização e cancelamento para Telegram."""
    return {
        "inline_keyboard": [
            [
                {
                    "text": "✅ Autorizar",
                    "callback_data": f"app_{action_id}",
                },
                {
                    "text": "🛑 Cancelar",
                    "callback_data": f"rej_{action_id}",
                },
            ]
        ]
    }


def is_authorized_slack_user(user_id: str, allowed_ids: Set[str]) -> bool:
    """Valida se o ID do usuário do Slack pertence à lista de IDs autorizados do Antonio."""
    return str(user_id) in allowed_ids


def is_authorized_telegram_user(user_id: int, allowed_chat_id: int) -> bool:
    """Valida se o ID do usuário do Telegram corresponde ao chat autorizado do Antonio."""
    return int(user_id) == int(allowed_chat_id)
