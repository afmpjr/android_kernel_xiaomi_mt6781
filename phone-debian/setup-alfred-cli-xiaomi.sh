#!/usr/bin/env bash
set -euo pipefail

# Sync governance docs, specialist profiles, ai-memory, CLI scripts, and Kaneo
# config from the notebook to Xiaomi (/root/*) so Alfred/agy/claude operate
# natively from Xiaomi. Does NOT start kaneo-dispatch on Xiaomi (stays on notebook).

SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"

echo "=== 1. Preparing directories and host packages on ${SSH_HOST} ==="
ssh "${SSH_HOST}" 'mkdir -p /root/.claude/agents /root/.claude/commands /root/.agents/skills/alfred /root/ai-memory /root/.config/kaneo /root/.config/alfred /root/projects /root/.local/bin /data/local/srv/alfred'
ssh "${SSH_HOST}" 'if ! command -v psql >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v rg >/dev/null 2>&1 || ! command -v rsync >/dev/null 2>&1; then DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq postgresql-client jq ripgrep rsync; fi'

echo "=== 2. Syncing governance docs, specialist profiles, and Alfred skill ==="
rsync -aL /home/afmpjr/AGENTS.md /home/afmpjr/AI_ONBOARDING.md /home/afmpjr/AI_AGENT_HOOKS.md "${SSH_HOST}:/root/"
rsync -aL --delete --exclude='*.bak-*' /home/afmpjr/.claude/agents/ "${SSH_HOST}:/root/.claude/agents/"
rsync -aL /home/afmpjr/Work/alfred/docs/persona/alfred-skill.md "${SSH_HOST}:/root/.claude/commands/alfred.md"
rsync -aL /home/afmpjr/Work/alfred/docs/persona/alfred-skill.md "${SSH_HOST}:/root/.agents/skills/alfred/SKILL.md"

echo "=== 3. Syncing core ai-memory and Kaneo pgpass ==="
rsync -aL \
  /home/afmpjr/ai-memory/INDEX.md \
  /home/afmpjr/ai-memory/status.md \
  /home/afmpjr/ai-memory/decisions.md \
  /home/afmpjr/ai-memory/team-rules.md \
  /home/afmpjr/ai-memory/fleur-debian-server-plan.md \
  /home/afmpjr/ai-memory/agents-protocol-details.md \
  /home/afmpjr/ai-memory/agents-kaneo-agile-flow.md \
  /home/afmpjr/ai-memory/voice-of-customer.md \
  /home/afmpjr/ai-memory/claude-oscar-workflow.md \
  "${SSH_HOST}:/root/ai-memory/"
rsync -aL /home/afmpjr/.config/kaneo/pgpass "${SSH_HOST}:/root/.config/kaneo/pgpass"
ssh "${SSH_HOST}" 'chown -R 0:0 /root/AGENTS.md /root/AI_ONBOARDING.md /root/AI_AGENT_HOOKS.md /root/.claude/agents /root/.claude/commands/alfred.md /root/.agents /root/ai-memory /root/.config/kaneo && chmod 700 /root/.config/kaneo && chmod 600 /root/.config/kaneo/pgpass'

echo "=== 4. Syncing scripts repo and ~/.local/bin symlinks ==="
rsync -a --delete \
  --exclude='__pycache__' \
  --exclude='.pytest_cache' \
  --exclude='.venv' \
  /mnt/dados/projects/scripts/ "${SSH_HOST}:/root/projects/scripts/"

# rsync -a keeps the workstation uid and modes; root executes these scripts
ssh "${SSH_HOST}" 'chown -R 0:0 /root/projects/scripts && chmod -R go-w /root/projects/scripts'
ssh "${SSH_HOST}" 'ln -sf /root/projects/scripts/kaneo-cli /root/.local/bin/kaneo
ln -sf /root/projects/scripts/kaneo-psql /root/.local/bin/kaneo-psql
ln -sf /root/projects/scripts/portfolio-scan /root/.local/bin/portfolio-scan
ln -sf /root/projects/scripts/ai-dispatch /root/.local/bin/ai-dispatch
ln -sf /root/projects/scripts/safe-commit /root/.local/bin/safe-commit
ln -sf /root/projects/scripts/context-recall /root/.local/bin/context-recall
ln -sf /root/projects/scripts/ai-memory-lint /root/.local/bin/ai-memory-lint
ln -sf /root/projects/scripts/record-script-invocation /root/.local/bin/record-script-invocation'

echo "=== 5. Ensuring /root/.bashrc exports PATH and verifying kaneo CLI ==="
ssh "${SSH_HOST}" 'grep -q "/root/.local/bin" /root/.bashrc || echo "export PATH=\"/root/.local/bin:\$PATH\"" >> /root/.bashrc'
ssh "${SSH_HOST}" 'PATH="/root/.local/bin:$PATH" kaneo get HC-358 >/dev/null && echo "XIAOMI_KANEO_CLI_OK"'
echo "SETUP_ALFRED_CLI_XIAOMI_OK"
