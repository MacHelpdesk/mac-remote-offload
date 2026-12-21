#!/bin/bash
# test_flow — copy records only files whose two SHA-256 sums are equal; remove deletes only
# recorded files that are unchanged here and still present there; restore brings back the
# recorded file to where it came from; where finds a file in the records.
set -u
. "$(dirname "$0")/lib.sh"

F="$H/Movies/Set"
fresh() { rm -rf "$F" "$DISK/backup" "$REMOTE_OFFLOAD_CONFIG"; mkdir -p "$F/sub" "$F/Lib.bundle"; echo aaaa > "$F/a.mp4"; echo bb > "$F/sub/b.mov"; echo p > "$F/Lib.bundle/p.mp4"; }
rec() { cat "$REMOTE_OFFLOAD_CONFIG/plans/$ID.record.tsv" 2>/dev/null; }
script() { printf '%s\n' "$2" > "$TMPD/$1"; /bin/chmod 755 "$TMPD/$1"; }   # NAME BODY

# copy: files arrive under the destination with their whole path, are recorded, nothing is deleted
fresh; newplan "$F"
out="$(run copy "$ID" "$DG" 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && ok || bad "copy exit $rc"
is "$out" copy_recorded 2 "copy"; is "$out" copy_failed 0 "copy"; is "$out" copy_not_ready 1 "copy"; is "$out" recorded_bytes 8 "copy"
[ "$(cat "$DEST$F/a.mp4" 2>/dev/null)" = aaaa ] && [ "$(cat "$DEST$F/sub/b.mov" 2>/dev/null)" = bb ] && ok || bad "the files did not arrive"
[ -f "$F/a.mp4" ] && [ -f "$F/sub/b.mov" ] && ok || bad "copy deleted a file here"
[ ! -e "$DEST$F/Lib.bundle" ] && ok || bad "a file inside a package was copied"
rec | grep -Fq "$(shasum -a 256 < "$F/a.mp4" | cut -c1-64)	5	" && rec | grep -Fq "	$F/a.mp4	$DEST$F/a.mp4" && ok || bad "the record does not hold the sum and both paths: $(rec)"
[ "$(stat -f %Lp "$DEST")" = 700 ] && ok || bad "the new destination folder is not private ($(stat -f %Lp "$DEST"))"
out="$(run copy "$ID" "$DG" 2>/dev/null)"; is "$out" copy_already 2 "second copy"; is "$out" copy_recorded 0 "second copy"

# status, then remove: both files go, the lines saying so are written, the record stays
out="$(run status "$ID")"; is "$out" here_present 2 "status"; is "$out" there_present 2 "status"; is "$out" nowhere 0 "status"
out="$(run remove "$ID" 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && ok || bad "remove exit $rc"
is "$out" remove_done 2 "remove"; is "$out" remove_failed 0 "remove"; is "$out" removed_bytes 8 "remove"
[ ! -e "$F/a.mp4" ] && [ ! -e "$F/sub/b.mov" ] && [ -f "$F/Lib.bundle/p.mp4" ] && ok || bad "remove did not delete exactly the recorded files"
[ "$(rec | grep -c .)" = 2 ] && [ "$(grep -c . "$REMOTE_OFFLOAD_CONFIG/plans/$ID.removed.tsv")" = 2 ] && ok || bad "record or removed list is not 2 lines"
out="$(run remove "$ID" 2>/dev/null)"; is "$out" remove_already 2 "second remove"; is "$out" remove_done 0 "second remove"
out="$(run status "$ID")"; is "$out" here_absent 2 "status after remove"; is "$out" only_here 0 "status after remove"
run plans | grep -q "^$ID	.*	other	2	2	2$" && ok || bad "plans after remove: $(run plans)"

# where: the origin of a moved file can be looked up here
out="$(run where "sub/b.mov")"
printf '%s\n' "$out" | grep -Fxq "$ID	other	absent	$F/sub/b.mov	$DEST$F/sub/b.mov" && ok || bad "where: $out"
run where "no-such-name" >/dev/null; [ $? -eq 3 ] && ok || bad "where with no match is not exit 3"

# restore one named file, then the rest; never overwrites; the copy there stays
out="$(run restore "$ID" "$F/a.mp4" 2>/dev/null)"; is "$out" restore_done 1 "restore one"
[ "$(cat "$F/a.mp4" 2>/dev/null)" = aaaa ] && [ ! -e "$F/sub/b.mov" ] && [ -f "$DEST$F/a.mp4" ] && ok || bad "restore of one file"
out="$(run restore "$ID" 2>/dev/null)"; is "$out" restore_done 1 "restore the rest"; is "$out" restore_present 1 "restore the rest"
[ "$(cat "$F/sub/b.mov" 2>/dev/null)" = bb ] && ok || bad "restore of the rest"
run restore "$ID" "$F/other.mp4" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "restoring a path that is not in the record was not refused"

# the copy on the other Mac differs (damaged in transfer): not recorded, so never removed
fresh; newplan "$F"
script badrsync "#!/bin/bash
\"$(command -v rsync)\" \"\$@\"; rc=\$?
printf x > \"$DEST$F/a.mp4\"
exit \$rc"
out="$(REMOTE_OFFLOAD_RSYNC="$TMPD/badrsync" run copy "$ID" "$DG" 2>/dev/null)"; rc=$?
[ "$rc" -eq 2 ] && ok || bad "a damaged copy should exit 2, got $rc"
is "$out" copy_recorded 1 "damaged copy"; is "$out" copy_failed 1 "damaged copy"
out="$(run remove "$ID" 2>/dev/null)"; is "$out" remove_done 1 "remove after a damaged copy"
[ -f "$F/a.mp4" ] && [ ! -e "$F/sub/b.mov" ] && ok || bad "the file whose copy was damaged was deleted"

# a broken transfer is tried again, and what arrived whole is skipped
fresh; newplan "$F"
script flaky "#!/bin/bash
n=\$(cat \"$TMPD/tries\" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n > \"$TMPD/tries\"
[ \$n -lt 3 ] && exit 12
exec \"$(command -v rsync)\" \"\$@\""
rm -f "$TMPD/tries"
out="$(REMOTE_OFFLOAD_RSYNC="$TMPD/flaky" run copy "$ID" "$DG" 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$TMPD/tries")" = 3 ] && ok || bad "a transfer that fails twice was not tried a third time (exit $rc, tries $(cat "$TMPD/tries"))"
is "$out" copy_recorded 2 "after two failed attempts"

# the list goes in batches: with a batch smaller than any file, one transfer per file
rm -rf "$H/Movies/Batch" "$DISK/backup" "$REMOTE_OFFLOAD_CONFIG"; mkdir -p "$H/Movies/Batch"
for n in 1 2 3; do head -c 1200000 /dev/zero > "$H/Movies/Batch/f$n.mp4"; done
newplan "$H/Movies/Batch"
script counting "#!/bin/bash
echo x >> \"$TMPD/calls\"
exec \"$(command -v rsync)\" \"\$@\""
rm -f "$TMPD/calls"
out="$(REMOTE_OFFLOAD_BATCH_MB=1 REMOTE_OFFLOAD_RSYNC="$TMPD/counting" run copy "$ID" "$DG" 2>/dev/null)"
is "$out" copy_recorded 3 "copy in batches"
[ "$(grep -c x "$TMPD/calls")" = 3 ] && ok || bad "three files larger than a batch did not make three transfers ($(grep -c x "$TMPD/calls"))"
rm -f "$TMPD/calls"; rm -rf "$DISK/backup" "$REMOTE_OFFLOAD_CONFIG"; newplan "$H/Movies/Batch"
out="$(REMOTE_OFFLOAD_BATCH_MB=3 REMOTE_OFFLOAD_RSYNC="$TMPD/counting" run copy "$ID" "$DG" 2>/dev/null)"
is "$out" copy_recorded 3 "copy in two batches"
[ "$(grep -c x "$TMPD/calls")" = 2 ] && ok || bad "3 x 1.2 MB with a 3 MB batch did not make two transfers ($(grep -c x "$TMPD/calls"))"

# the transfer does nothing at all: nothing recorded, nothing removed
fresh; newplan "$F"
script norsync "#!/bin/bash
exit 0"
out="$(REMOTE_OFFLOAD_RSYNC="$TMPD/norsync" run copy "$ID" "$DG" 2>/dev/null)"; is "$out" copy_recorded 0 "no transfer"; is "$out" copy_failed 2 "no transfer"
out="$(run remove "$ID" 2>/dev/null)"; is "$out" remove_done 0 "remove with nothing recorded"
[ -f "$F/a.mp4" ] && [ -f "$F/sub/b.mov" ] && ok || bad "a file was deleted with nothing recorded"

# remove leaves a file alone when: it changed here after its sum; the copy there is gone
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1
echo more >> "$F/a.mp4"; rm "$DEST$F/sub/b.mov"
out="$(run status "$ID")"; is "$out" here_changed 1 "status of a changed file"; is "$out" there_missing 1 "status of a missing copy"; is "$out" only_here 1 "only here"
out="$(run remove "$ID" 2>/dev/null)"; rc=$?
[ "$rc" -eq 2 ] && ok || bad "remove with nothing safe should exit 2, got $rc"
is "$out" remove_done 0 "changed here, missing there"; is "$out" remove_failed 2 "changed here, missing there"
[ -f "$F/a.mp4" ] && [ -f "$F/sub/b.mov" ] && ok || bad "an unsafe file was deleted"

# ... when the copy there has another size; when the other Mac does not answer
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1
echo zz > "$DEST$F/a.mp4"
out="$(run remove "$ID" 2>/dev/null)"; is "$out" remove_done 1 "another size there"; is "$out" remove_failed 1 "another size there"
[ -f "$F/a.mp4" ] && ok || bad "a file whose copy has another size was deleted"
# ... when the copy there has the same size but other content (it went bad after the record)
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1
printf 'aaaX\n' > "$DEST$F/a.mp4"
out="$(run status "$ID")"; is "$out" there_present 2 "a damaged copy of the same size looks present"
out="$(run remove "$ID" 2>/dev/null)"; rc=$?
[ "$rc" -eq 2 ] && ok || bad "a damaged copy of the same size should exit 2, got $rc"
is "$out" remove_done 1 "same size, other content"; is "$out" remove_failed 1 "same size, other content"
[ "$(cat "$F/a.mp4" 2>/dev/null)" = aaaa ] && ok || bad "the good copy here was deleted while the copy there was damaged"

fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1
out="$(SSH_DOWN=1 run remove "$ID" 2>/dev/null)"; is "$out" remove_done 0 "other Mac unreachable"; is "$out" remove_failed 2 "other Mac unreachable"
out="$(SSH_DOWN=1 run status "$ID")"; is "$out" there_unknown 2 "status when unreachable"
[ -f "$F/a.mp4" ] && [ -f "$F/sub/b.mov" ] && ok || bad "a file was deleted while the other Mac did not answer"

# a file removed here and then gone there too is reported as nowhere; restore says so
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1; run remove "$ID" >/dev/null 2>&1
rm "$DEST$F/a.mp4"
out="$(run status "$ID")"; is "$out" nowhere 1 "nowhere"
out="$(run restore "$ID" 2>/dev/null)"; rc=$?
[ "$rc" -eq 2 ] && ok || bad "restore with a missing copy should exit 2, got $rc"
is "$out" restore_done 1 "restore with one copy missing"; is "$out" restore_failed 1 "restore with one copy missing"

# restore does not count a copy that changed on the other Mac
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1; run remove "$ID" >/dev/null 2>&1
echo XXXX > "$DEST$F/a.mp4"
out="$(run restore "$ID" "$F/a.mp4" 2>/dev/null)"; is "$out" restore_done 0 "restore of a changed copy"; is "$out" restore_failed 1 "restore of a changed copy"

# restore does not take a link the other Mac put in place of the file, and leaves no staging folder
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1; run remove "$ID" >/dev/null 2>&1
echo secret > "$TMPD/secret"; rm "$DEST$F/a.mp4"; ln -s "$TMPD/secret" "$DEST$F/a.mp4"
out="$(run restore "$ID" 2>/dev/null)"; is "$out" restore_done 1 "restore with a link planted"; is "$out" restore_failed 1 "restore with a link planted"
[ ! -e "$F/a.mp4" ] && [ ! -L "$F/a.mp4" ] && ok || bad "a link from the other Mac was put in place"
[ -z "$(ls -d "$REMOTE_OFFLOAD_CONFIG"/staging.* 2>/dev/null)" ] && ok || bad "a staging folder was left behind"

# restore does not overwrite a file that appeared here meanwhile
fresh; newplan "$F"; run copy "$ID" "$DG" >/dev/null 2>&1; run remove "$ID" >/dev/null 2>&1
echo mine > "$F/a.mp4"
out="$(run restore "$ID" 2>/dev/null)"; is "$out" restore_present 1 "a file is here again"; is "$out" restore_done 1 "a file is here again"
[ "$(cat "$F/a.mp4")" = mine ] && ok || bad "restore overwrote a file here"

# copy: wrong digest, edited plan, source changed after the plan
fresh; newplan "$F"
run copy "$ID" 000000000000 >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a wrong digest was not refused"
run copy "$ID" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "a missing digest was not refused"
[ ! -e "$DEST" ] && ok || bad "a refused copy created the destination"
echo more >> "$F/a.mp4"
out="$(run copy "$ID" "$DG" 2>/dev/null)"; is "$out" copy_recorded 1 "source changed"; is "$out" copy_failed 1 "source changed"
[ ! -e "$DEST$F/a.mp4" ] && ok || bad "a changed source was copied"
fresh; newplan "$F/a.mp4"
printf 'ready\t1\t1\t%s\t%s\n' "$F/sub/b.mov" "$DEST/x" >> "$REMOTE_OFFLOAD_CONFIG/plans/$ID.tsv"
run copy "$ID" "$DG" >/dev/null 2>&1; [ $? -eq 64 ] && ok || bad "an edited plan was not refused"

# a plan whose destination was edited to hold a command is refused, even with its new digest
fresh; newplan "$F/a.mp4"; P="$REMOTE_OFFLOAD_CONFIG/plans/$ID.tsv"
sed -i '' "s|^# dest=.*|# dest=/tmp/x'; touch $TMPD/pwned; '|" "$P"
run copy "$ID" "$(shasum -a 256 < "$P" | cut -c1-12)" >/dev/null 2>&1; [ $? -eq 64 ] && [ ! -e "$TMPD/pwned" ] && ok || bad "a destination holding a command was run by copy"
run remove "$ID" >/dev/null 2>&1; run status "$ID" >/dev/null 2>&1; run restore "$ID" >/dev/null 2>&1
[ ! -e "$TMPD/pwned" ] && ok || bad "a command from the plan's destination was run"

# stopped part-way (TERM) during remove: what is gone is what the removed list says
rm -rf "$H/Movies/Many" "$DISK/backup" "$REMOTE_OFFLOAD_CONFIG"; mkdir -p "$H/Movies/Many"
i=0; while [ $i -lt 150 ]; do echo "$i" > "$H/Movies/Many/f$i.mp4"; i=$((i+1)); done
newplan "$H/Movies/Many"; run copy "$ID" "$DG" >/dev/null 2>&1
/bin/bash "$TOOL" remove "$ID" > "$TMPD/stopped" 2>/dev/null &
pid=$!
i=0; while [ $i -lt 400 ] && [ "$(count_files "$H/Movies/Many")" = 150 ]; do sleep 0.05; i=$((i+1)); done
kill -TERM "$pid" 2>/dev/null; wait "$pid"; rc=$?
left="$(count_files "$H/Movies/Many")"; listed="$(awk 'END { print NR }' "$REMOTE_OFFLOAD_CONFIG/plans/$ID.removed.tsv")"
[ "$rc" -eq 143 ] || [ "$rc" -eq 0 ] && ok || bad "a stopped remove exited $rc"
[ "$((left + listed))" = 150 ] && ok || bad "stopped remove: $left left + $listed listed is not 150"
[ "$(val "$(cat "$TMPD/stopped")" remove_done)" = "$listed" ] && ok || bad "stopped remove: reported $(val "$(cat "$TMPD/stopped")" remove_done), listed $listed"
[ "$rc" -eq 143 ] && [ "$left" -gt 0 ] && echo "  (stopped with $left of 150 still here)"
run restore "$ID" >/dev/null 2>&1
[ "$(count_files "$H/Movies/Many")" = 150 ] && ok || bad "restore after a stopped remove did not bring every file back"

finish test_flow
