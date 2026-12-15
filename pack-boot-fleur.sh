#!/usr/bin/env bash
set -euo pipefail

RESCUE_DIR="/mnt/btrfs/afmpjr/phone-rescue"
BACKUP_BOOT="${RESCUE_DIR}/lineage-23.2-backup/boot_b.img"
WORK_DIR="${RESCUE_DIR}/magisk-work"
STAGE_DIR="${WORK_DIR}/stage"
MAGISKBOOT="${WORK_DIR}/lib/x86_64/libmagiskboot.so"
ARM64_DIR="${WORK_DIR}/lib/arm64-v8a"
KERNEL_OUT="/mnt/dados/projects/fleur-kernel/out/arch/arm64/boot"
OUT_IMG="${RESCUE_DIR}/lineage-23.2-backup/boot_b_fleur_docker_magisk.img"

rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}"
cd "${STAGE_DIR}"

cp -f "${BACKUP_BOOT}" stock_boot.img
"${MAGISKBOOT}" unpack -h stock_boot.img

echo "=== Original boot header ==="
cat header
echo "=== Extracted files ==="
ls -lh
file kernel ramdisk.cpio 2>/dev/null || true

if [[ "${1:-}" == "--inspect" ]]; then
  exit 0
fi

# 1. Strip cgroup_disable=memory from boot header cmdline
sed -i 's/ cgroup_disable=memory//g; s/cgroup_disable=memory //g' header
echo "=== Patched boot header ==="
cat header

# 2. Replace kernel with newly built Image (magiskboot compresses raw Image -> gzip on repack)
cp -f "${KERNEL_OUT}/Image" kernel
if [[ -f "${KERNEL_OUT}/dts/mediatek/mt6781.dtb" ]]; then
  cp -f "${KERNEL_OUT}/dts/mediatek/mt6781.dtb" dtb
fi

# 3. Patch dtb fstab if present
for dt in dtb kernel_dtb extra; do
  if [[ -f "$dt" ]]; then
    "${MAGISKBOOT}" dtb "$dt" patch || true
  fi
done

# 4. Patch ramdisk with Magisk v31.1 (arm64-v8a)
export KEEPVERITY=false
export KEEPFORCEENCRYPT=false
SHA1=$("${MAGISKBOOT}" sha1 stock_boot.img 2>/dev/null || true)
cp -af ramdisk.cpio ramdisk.cpio.orig

"${MAGISKBOOT}" compress=xz "${ARM64_DIR}/libmagisk.so" magisk.xz
"${MAGISKBOOT}" compress=xz "${ARM64_DIR}/libinit-ld.so" init-ld.xz

cat > config <<EOF
KEEPVERITY=false
KEEPFORCEENCRYPT=false
RECOVERYMODE=false
VENDORBOOT=false
SHA1=${SHA1}
EOF

"${MAGISKBOOT}" cpio ramdisk.cpio \
  "add 0750 init ${ARM64_DIR}/libmagiskinit.so" \
  "mkdir 0750 overlay.d" \
  "mkdir 0750 overlay.d/sbin" \
  "add 0644 overlay.d/sbin/magisk.xz magisk.xz" \
  "add 0644 overlay.d/sbin/init-ld.xz init-ld.xz" \
  "patch" \
  "backup ramdisk.cpio.orig" \
  "mkdir 000 .backup" \
  "add 000 .backup/.magisk config"

# 5. Repack boot image
"${MAGISKBOOT}" repack stock_boot.img "${OUT_IMG}"
echo "=== Repacked image ==="
ls -lh "${OUT_IMG}"
unpack_bootimg --boot_img "${OUT_IMG}" --out "${STAGE_DIR}/verify_unpack"
