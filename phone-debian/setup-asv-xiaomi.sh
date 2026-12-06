#!/usr/bin/env bash
set -euo pipefail

SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"

echo "=== 1. Syncing ai-session-vault source (1.4 MB) and /root/.local/bin/asv ==="
rsync -a --delete --exclude='__pycache__' --exclude='.pytest_cache' \
  /mnt/dados/projects/ai-session-vault/ "${SSH_HOST}:/data/local/projects/ai-session-vault/"
scp -q /home/afmpjr/.local/bin/asv "${SSH_HOST}:/root/.local/bin/asv"
ssh "${SSH_HOST}" 'chown -R 0:0 /data/local/projects/ai-session-vault /root/.local/bin/asv && chmod 0755 /root/.local/bin/asv'

echo "=== 2. Testing asv binary on Xiaomi ==="
ssh "${SSH_HOST}" 'PATH=/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin asv --version'

echo "=== 3. Syncing ~/.ai-session-vault (3.1 GB) to /data/local/ai-session-vault ==="
ssh "${SSH_HOST}" 'mkdir -p /data/local/ai-session-vault && ln -sfn /data/local/ai-session-vault /root/.ai-session-vault'
rsync -a --delete /home/afmpjr/.ai-session-vault/ "${SSH_HOST}:/data/local/ai-session-vault/"
ssh "${SSH_HOST}" 'chown -R 0:0 /data/local/ai-session-vault /root/.ai-session-vault'

echo "=== 4. Verifying asv status and context-recall on Xiaomi ==="
ssh "${SSH_HOST}" 'PATH=/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root asv status --json'
ssh "${SSH_HOST}" 'PATH=/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root context-recall "fleur" | head -n 10'
echo "SETUP_ASV_XIAOMI_OK"
