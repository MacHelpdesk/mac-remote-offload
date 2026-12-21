#!/bin/bash
# test_plan — plan lists media files only, gives every row one state from the closed list,
# refuses a host or destination it cannot put safely into a command, and changes nothing.
set -u
. "$(dirname "$0")/lib.sh"

F="$H/Movies/Footage"
mkdir -p "$F/sub" "$F/Lib.bundle" "$H/Else"
echo aaaa > "$F/a.mp4"; echo bb > "$F/B.MOV"; echo c > "$F/sub/c.wav"; echo n > "$F/notes.txt"; echo p > "$F/Lib.bundle/in.mp4"
ln -s "$F/a.mp4" "$F/linked.mp4"

newplan "$F"; out="$OUT"
is "$out" rows_ready 3 "folder plan"; is "$out" rows_in_package 1 "folder plan"; is "$out" bytes_ready 10 "folder plan"
is "$out" host other "host"; is "$out" dest "$DEST" "dest"; is "$out" scan_errors 0 "scan"; is "$out" space_enough yes "space"
rows="$(run show "$ID")"
printf '%s\n' "$rows" | grep -Fxq "ready	5	$F/a.mp4	$DEST$F/a.mp4" && ok || bad "a.mp4 row: $rows"
printf '%s\n' "$rows" | grep -q 'notes.txt\|linked.mp4' && bad "a text file or a symlink was listed" || ok
[ ! -e "$DEST" ] && [ -f "$F/a.mp4" ] && ok || bad "plan changed something"
[ "$DG" = "$(shasum -a 256 < "$REMOTE_OFFLOAD_CONFIG/plans/$ID.tsv" | cut -c1-12)" ] && ok || bad "digest is not that of the plan file"
run plans | grep -q "^$ID	.*	other	3	0	0$" && ok || bad "plans row: $(run plans)"

# something already at the path on the other Mac: conflict, not overwritten
mkdir -p "$DEST$F"; echo theirs > "$DEST$F/a.mp4"
newplan "$F"; is "$OUT" rows_conflict 1 "existing file there"; is "$OUT" rows_ready 2 "existing file there"
rm -rf "$DEST"

# a named file must be media; the same file named twice is one row; cloud folders are not ready
run plan --host other --dest "$DEST" "$F/notes.txt" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a named file that is not media was not refused"
newplan "$F/a.mp4" "$F"; is "$OUT" rows_ready 3 "the same file named twice"
echo d > "$H/Library/CloudStorage/Dropbox/d.mp4"
newplan "$H/Library/CloudStorage/Dropbox/d.mp4"; is "$OUT" rows_in_cloud_folder 1 "source in a cloud folder"; is "$OUT" rows_ready 0 "source in a cloud folder"
echo q > "$H/Else/noanswer.mp4"; newplan "$H/Else/noanswer.mp4"; is "$OUT" rows_in_package 1 "no answer about packages"
t="$H/Else/ta	b.mp4"; echo t > "$t"; newplan "$t"; is "$OUT" rows_unsafe_name 1 "tab in a name"
b="$H/Else/back\\slash.mp4"; echo t > "$b"; newplan "$b"; is "$OUT" rows_unsafe_name 1 "backslash in a name"

c="$H/Else/c$(printf '\r')r.mp4"; echo t > "$c"; newplan "$c"; is "$OUT" rows_unsafe_name 1 "CR in a name"
echo r > "$H/Else/fork.mp4"; printf 'resource' > "$H/Else/fork.mp4/..namedfork/rsrc" 2>/dev/null
if [ -s "$H/Else/fork.mp4/..namedfork/rsrc" ]; then newplan "$H/Else/fork.mp4"; is "$OUT" rows_resource_fork 1 "a file with a resource fork"; is "$OUT" rows_ready 0 "a file with a resource fork"; fi

# --min-mb, nothing found
head -c 2100000 /dev/zero > "$H/Else/big.mov"
newplan --min-mb 2 "$H/Else/big.mov" "$F/a.mp4"; is "$OUT" rows_ready 1 "--min-mb"; is "$OUT" below_min 1 "--min-mb"
run plan --host other --dest "$DEST" --min-mb 08 "$H/Else/big.mov" >/dev/null 2>&1; [ $? -eq 3 ] && ok || bad "--min-mb 08 did not mean 8"
mkdir -p "$H/Empty"; run plan --host other --dest "$DEST" "$H/Empty" >/dev/null 2>&1; [ $? -eq 3 ] && ok || bad "an empty folder is not exit 3"

# refused: hosts and destinations that cannot go safely into a command; unreachable; read-only
n0="$(ls "$REMOTE_OFFLOAD_CONFIG/plans" | grep -c .)"
for h in "" "-oProxyCommand=x" "a b" 'a;b' 'a$(x)' "a'b"; do
  run plan --host "$h" --dest "$DEST" "$F/a.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "host '$h' was not refused"
done
for d in "" "relative/dir" "/" "/a b" "/a'b" '/a$(x)' "/a/../b" "/a;b" "/a
b"; do
  run plan --host other --dest "$d" "$F/a.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "destination '$d' was not refused"
done
SSH_DOWN=1 run plan --host other --dest "$DEST" "$F/a.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "an unreachable host was not refused"
# the other Mac answers the first questions and then stops answering: not "nothing is there"
printf '#!/bin/bash\nn=$(cat "%s" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "%s"; [ $n -ge 3 ] && exit 255\nshift; exec /bin/sh -c "$*"\n' "$BASE/calls" "$BASE/calls" > "$BASE/flaky"; /bin/chmod 755 "$BASE/flaky"
rm -f "$BASE/calls"; REMOTE_OFFLOAD_SSH="$BASE/flaky" run plan --host other --dest "$DEST" "$F/a.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a failed look at the other Mac was read as no conflict"
mkdir -p "$DISK/ro"; /bin/chmod 555 "$DISK/ro"
if [ "$(id -u)" -ne 0 ]; then run plan --host other --dest "$DISK/ro/x" "$F/a.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a read-only destination was not refused"; fi
/bin/chmod 755 "$DISK/ro"
[ "$(ls "$REMOTE_OFFLOAD_CONFIG/plans" | grep -c .)" = "$n0" ] && ok || bad "a refused plan wrote a plan file"

# sources: a symlink, a missing path, no source, a huge --min-mb
ln -s "$F" "$H/Movies/Link"
for a in "$H/Movies/Link" "$H/nope"; do run plan --host other --dest "$DEST" "$a" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "source $a was not refused"; done
run plan --host other --dest "$DEST" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "no source was not refused"
run plan --host other --dest "$DEST" --min-mb 10000000000000 "$F/a.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a huge --min-mb was not refused"
run show "../x" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a path as plan id was not refused"
run >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "no subcommand is not exit 64"

finish test_plan
