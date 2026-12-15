#!/bin/bash
set -euo pipefail

export HOME=/root
export TMPDIR=/tmp
export DEBIAN_FRONTEND=noninteractive
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

dpkg --configure -a || true

# Android /data is nosuid; root inside chroot doesn't need _apt user dropping privileges
# into unresolvable seccomp/sandbox if group/user permissions collide, though let's keep standard apt
# and disable sandbox only if needed; check standard first.
apt-get update -o Acquire::http::Timeout=30
apt-get install -y --no-install-recommends \
  openssh-server ca-certificates curl gnupg iptables iproute2 \
  procps sudo nano htop git lsb-release

# Use iptables-nft to keep Docker rules cleanly isolated from Android netd legacy xt_quota2 tables
if command -v iptables-nft >/dev/null 2>&1; then
  update-alternatives --set iptables /usr/sbin/iptables-nft || true
  update-alternatives --set ip6tables /usr/sbin/ip6tables-nft || true
fi

# Install Docker Engine (official Debian Bookworm arm64 repo)
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat > /etc/apt/sources.list.d/docker.list <<'EOF'
deb [arch=arm64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable
EOF

apt-get update -o Acquire::http::Timeout=30
apt-get install -y --no-install-recommends \
  docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# Configure containerd to avoid snapshotters unsupported on 4.19 Android chroot
mkdir -p /etc/containerd
cat > /etc/containerd/config.toml <<'EOF'
version = 3
disabled_plugins = [
  "io.containerd.snapshotter.v1.btrfs",
  "io.containerd.snapshotter.v1.devmapper",
  "io.containerd.snapshotter.v1.zfs",
  "io.containerd.snapshotter.v1.blockfile"
]
EOF

# Configure Docker daemon cleanly for Android Wi-Fi subnet (192.168.1.0/24)
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "storage-driver": "overlay2",
  "default-address-pools": [
    {
      "base": "172.20.0.0/14",
      "size": 24
    }
  ],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF

# Configure SSHD on port 2222 (key-only root login)
mkdir -p /run/sshd /root/.ssh
chmod 0700 /root/.ssh
ssh-keygen -A

cat > /etc/ssh/sshd_config.d/99-fleur.conf <<'EOF'
Port 2222
ListenAddress 0.0.0.0
PermitRootLogin prohibit-password
PubkeyAuthentication yes
PasswordAuthentication no
PrintMotd no
PrintLastLog no
EOF

/usr/sbin/sshd -t
echo "DEBIAN_DOCKER_SETUP_OK"
