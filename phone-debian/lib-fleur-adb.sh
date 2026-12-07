# Shared by the ADB installers. Source it; do not execute.
SERIAL="${FLEUR_ADB_SERIAL:-${ANDROID_SERIAL:-SOCAAUSKL7WONBX8}}"

root() { adb -s "$SERIAL" shell "su -c '$1'"; }

# Streams a file straight into a root-owned destination. Nothing is staged in
# /data/local/tmp, where the shell user could swap or rewrite it before the move.
push_root() {
  local src="$1" dest="$2" mode="${3:-0755}" want got
  adb -s "$SERIAL" shell -T "su -c 'umask 077; cat > $dest.new && chown 0:0 $dest.new && chmod $mode $dest.new'" <"$src"
  want="$(sha256sum "$src" | cut -d' ' -f1)"
  got="$(root "sha256sum $dest.new" | cut -d' ' -f1)"
  [ "$want" = "$got" ] || { echo "ERROR: checksum mismatch for $dest" >&2; return 1; }
  root "mv $dest.new $dest"
}
