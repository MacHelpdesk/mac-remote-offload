# lib — shared setup for the tests: a throwaway home, a folder that stands for the other
# Mac's disk, and the stand-ins for ssh and package.js. Sourced, not run.
cd "$(dirname "$0")/.." || exit 2
TOOL="$PWD/plugin/scripts/remote-offload.sh"
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
BASE="$(cd "$TMPD" && pwd -P)"
H="$BASE/home"; DISK="$BASE/disk"; DEST="$DISK/backup"
mkdir -p "$H/Movies" "$H/Library/CloudStorage/Dropbox" "$DISK"
export HOME="$H" REMOTE_OFFLOAD_CONFIG="$H/.config/mac-remote-offload"
# The stand-ins are run through /bin/bash, so they need no execute permission.
export REMOTE_OFFLOAD_SSH="/bin/bash $PWD/tests/stubs/ssh" REMOTE_OFFLOAD_PACKAGE="$BASE/package"
printf '#!/bin/bash\nexec /bin/bash "%s"\n' "$PWD/tests/stubs/package" > "$BASE/package"
/bin/chmod 755 "$BASE/package"

pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
run() { /bin/bash "$TOOL" "$@"; }
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }
is()  { [ "$(val "$1" "$2")" = "$3" ] && ok || bad "$4: $2 is '$(val "$1" "$2")', want '$3'"; }
finish() { echo "$1: $pass passed, $fail failed"; [ "$fail" -eq 0 ]; }
count_files() { ls -1AR "$1" 2>/dev/null | grep -c '\.mp4$'; }   # mp4 files under a folder
newplan() { OUT="$(run plan --host other --dest "$DEST" "$@")"; ID="$(val "$OUT" plan_id)"; DG="$(val "$OUT" plan_digest)"; }
