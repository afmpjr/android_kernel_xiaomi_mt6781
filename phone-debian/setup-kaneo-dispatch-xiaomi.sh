#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SSH_HOST="${XIAOMI_SSH_HOST:-fleur-debian}"

echo "=== 1. Creating compatibility layout and symlinks on ${SSH_HOST} ==="
ssh "${SSH_HOST}" 'mkdir -p /data/local/projects/shared-services /data/local/qa /root/.local/state/monitor-status /root/.local/state/shared-monitor-status /root/ai-memory/jobs /mnt/dados /mnt/btrfs/afmpjr /home/afmpjr/Work /home/afmpjr/.local/state
rm -rf /mnt/dados/projects /mnt/btrfs/afmpjr/qa /home/afmpjr/Work/alfred /home/afmpjr/.local/state/monitor-status /data/local/projects/shared-services/monitor-status
ln -sfn /data/local/projects /mnt/dados/projects
ln -sfn /root/projects/scripts /data/local/projects/scripts
ln -sfn /data/local/projects/alfred /home/afmpjr/Work/alfred
ln -sfn /root/.local/state/monitor-status /home/afmpjr/.local/state/monitor-status
ln -sfn /root/.local/state/shared-monitor-status /data/local/projects/shared-services/monitor-status
ln -sfn /data/local/qa /mnt/btrfs/afmpjr/qa'

echo "=== 2. Syncing project repositories (~244 MB total) and sprint-codenames.json ==="
COMMON_EXCLUDES=(
  --exclude='node_modules/'
  --exclude='rent-worktrees/'
  --exclude='dist/'
  --exclude='.venv/'
  --exclude='__pycache__/'
  --exclude='.pytest_cache/'
  --exclude='backups/'
  --exclude='data/models/'
  --exclude='data/monitor/'
  --exclude='*.bak-*'
)

rsync -a "${COMMON_EXCLUDES[@]}" /mnt/dados/projects/rent/ "${SSH_HOST}:/data/local/projects/rent/"
rsync -a "${COMMON_EXCLUDES[@]}" /mnt/dados/projects/habitin-radar/ "${SSH_HOST}:/data/local/projects/habitin-radar/"
rsync -a "${COMMON_EXCLUDES[@]}" /mnt/dados/projects/marble/ "${SSH_HOST}:/data/local/projects/marble/"
rsync -a "${COMMON_EXCLUDES[@]}" /mnt/dados/projects/save-my-time/ "${SSH_HOST}:/data/local/projects/save-my-time/"
rsync -a "${COMMON_EXCLUDES[@]}" /mnt/dados/projects/wa-links/ "${SSH_HOST}:/data/local/projects/wa-links/"
rsync -a "${COMMON_EXCLUDES[@]}" /home/afmpjr/Work/alfred/ "${SSH_HOST}:/data/local/projects/alfred/"
rsync -a /mnt/dados/projects/sprint-codenames.json "${SSH_HOST}:/data/local/projects/sprint-codenames.json"

echo "=== 3. Configuring git, mem-guard, and runner symlinks on ${SSH_HOST} ==="
ssh "${SSH_HOST}" 'cat > /root/.gitconfig <<'\''EOF'\''
[init]
	defaultbranch = main
[pull]
	rebase = true
[push]
	autosetupremote = true
[user]
	name = Antonio Francisco
	email = afmpjr@outlook.com
[credential "https://github.com"]
	helper =
	helper = !/usr/bin/gh auth git-credential
[credential "https://gist.github.com"]
	helper =
	helper = !/usr/bin/gh auth git-credential
[core]
	filemode = false
[merge]
	autoedit = false
[safe]
	directory = *
EOF

cat > /root/.config/mem-guard.json <<'\''EOF'\''
{
  "start_min_mib": 1200,
  "critical_mib": 700,
  "qa_root": "/data/local/qa"
}
EOF

ln -sf /root/projects/scripts/kaneo-dispatch /root/.local/bin/kaneo-dispatch
ln -sf /root/projects/scripts/kaneo-pipeline /root/.local/bin/kaneo-pipeline
ln -sf /root/projects/scripts/agy-run.sh /root/.local/bin/agy-run.sh
ln -sf /root/projects/scripts/claude-run.sh /root/.local/bin/claude-run.sh
ln -sf /root/projects/scripts/quota-gate.py /root/.local/bin/quota-gate.py
ln -sf /root/projects/scripts/mem-guard /root/.local/bin/mem-guard
ln -sf /root/projects/scripts/token-watch /root/.local/bin/token-watch
ln -sf /root/projects/scripts/finops_quota_collector.py /root/.local/bin/finops-quota-collector
ln -sf /root/projects/scripts/delivery-watch /root/.local/bin/delivery-watch
chown -R 0:0 /data/local/projects /data/local/qa /root/.gitconfig /root/.config/mem-guard.json /root/.local/state && chmod -R go-w /data/local/projects'

echo "=== 4. Handover: stopping notebook kaneo-dispatch.service and migrating state ==="
systemctl --user disable --now kaneo-dispatch.service || true
sleep 2
rsync -a /home/afmpjr/ai-memory/jobs/kaneo-dispatch-state.json "${SSH_HOST}:/root/ai-memory/jobs/kaneo-dispatch-state.json"
rsync -a /home/afmpjr/.local/state/monitor-status/claude-quota-status.json "${SSH_HOST}:/root/.local/state/monitor-status/claude-quota-status.json"
rsync -a /mnt/dados/projects/shared-services/monitor-status/agy-quota-status.json "${SSH_HOST}:/root/.local/state/shared-monitor-status/agy-quota-status.json"
ssh "${SSH_HOST}" 'chown 0:0 /root/ai-memory/jobs/kaneo-dispatch-state.json /root/.local/state/monitor-status/claude-quota-status.json /root/.local/state/shared-monitor-status/agy-quota-status.json'

echo "=== 5. Refreshing FinOps quota snapshots and dry-running dispatcher on ${SSH_HOST} ==="
ssh "${SSH_HOST}" 'PATH=/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root python3 /root/projects/scripts/finops_quota_collector.py --json'
ssh "${SSH_HOST}" 'PATH=/root/.local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root kaneo-dispatch --dry-run'

echo "=== 6. Installing /usr/local/sbin/start-kaneo-dispatch.sh and launching daemon ==="
scp -q "${DIR}/start-kaneo-dispatch-xiaomi.sh" "${SSH_HOST}:/usr/local/sbin/start-kaneo-dispatch.sh"
ssh "${SSH_HOST}" 'chown 0:0 /usr/local/sbin/start-kaneo-dispatch.sh && chmod 0755 /usr/local/sbin/start-kaneo-dispatch.sh
for f in /run/kaneo-dispatch/*.pid; do
  [ -f "$f" ] || continue
  p=$(cat "$f" 2>/dev/null || true)
  [ -n "$p" ] && kill "$p" 2>/dev/null || true
done
rm -f /run/kaneo-dispatch/*.pid
/usr/local/sbin/start-kaneo-dispatch.sh
sleep 3
for f in /run/kaneo-dispatch/*.pid; do
  p=$(cat "$f")
  echo "$f -> PID=$p"
  kill -0 "$p"
done
tail -n 15 /var/log/kaneo-dispatch.log'
echo "SETUP_KANEO_DISPATCH_XIAOMI_OK"
