#!/usr/bin/env bash
set -euo pipefail

# Optimize Xiaomi (LineageOS 23.2 / Android 16) for headless 24/7 server operation.
# Reversible: every disabled package can be restored with `adb shell pm enable <pkg>`.

SERIAL="SOCAAUSKL7WONBX8"
ADB=(adb -s "${SERIAL}")

echo "=== 1. Turning off unused radios, screen-on-charge, ambient wake, and animations ==="
"${ADB[@]}" shell svc bluetooth disable || true
"${ADB[@]}" shell svc nfc disable || true

"${ADB[@]}" shell settings put global stay_on_while_plugged_in 0
"${ADB[@]}" shell settings put global ambient_enabled 0
"${ADB[@]}" shell settings put global ambient_tilt_to_wake 0
"${ADB[@]}" shell settings put global ambient_touch_to_wake 0
"${ADB[@]}" shell settings put global wifi_wakeup_enabled 0
"${ADB[@]}" shell settings put global wifi_power_save 0
"${ADB[@]}" shell settings put global assisted_gps_enabled 0
"${ADB[@]}" shell settings put global mobile_data_always_on 0
"${ADB[@]}" shell settings put global window_animation_scale 0
"${ADB[@]}" shell settings put global transition_animation_scale 0
"${ADB[@]}" shell settings put global animator_duration_scale 0
"${ADB[@]}" shell settings put system screen_off_timeout 15000

echo "=== 2. Disabling non-essential background/UI Android packages (safe, reversible) ==="
# Note: preserves android, systemui, settings, networkstack, wifi, shell, magisk, phone/ims, and MediaProvider FUSE.
PACKAGES=(
  org.lineageos.updater
  com.google.android.gms
  com.google.android.gsf
  com.android.vending
  org.lineageos.profiles
  org.lineageos.aperture
  com.google.android.apps.googlecamera.fishfood
  org.lineageos.glimpse
  com.android.gallery3d
  com.android.fmradio
  org.lineageos.recorder
  org.lineageos.etar
  com.android.deskclock
  com.android.calculator2
  com.android.musicfx
  com.android.egg
  com.android.bips
  com.android.dreams.basic
  com.android.dreams.phototable
  com.android.bluetoothmidiservice
  com.android.apps.tag
  com.stevesoltys.seedvault
  com.android.calllogbackup
  com.android.sharedstoragebackup
  org.calyxos.backup.contacts
  com.android.ondevicepersonalization.services
  com.android.adservices.api
  com.android.federatedcompute.services
  com.duckduckgo.mobile.android
  org.fdroid.fdroid
)

for pkg in "${PACKAGES[@]}"; do
  if "${ADB[@]}" shell pm disable-user --user 0 "${pkg}" >/dev/null 2>&1; then
    echo "disabled: ${pkg}"
  else
    echo "skip/missing: ${pkg}"
  fi
done

echo "=== 3. Stopping idle cached UI/shell apps (kept installed for recovery) ==="
for app in com.termux com.topjohnwu.magisk com.android.settings com.android.documentsui; do
  "${ADB[@]}" shell am force-stop "${app}" || true
done

"${ADB[@]}" shell pm trim-caches 512M >/dev/null 2>&1 || true

echo "=== 4. Post-tuning memory snapshot ==="
ssh fleur-debian "free -h; cat /sys/class/power_supply/battery/status /sys/class/power_supply/battery/capacity /sys/class/power_supply/battery/temp | tr '\n' ' '; echo ''"
echo "ANDROID_SERVER_TUNE_OK"
