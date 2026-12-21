#!/bin/bash
# remote-offload — move media files to a disk of another Mac over SSH, and keep a record
# on this Mac of where every file came from, so that it can be brought back.
#
#   remote-offload.sh plan --host HOST --dest DIR [--min-mb N] SOURCE...
#                                    list what would be moved and write it down as a plan.
#                                    A SOURCE is a folder (its media files are listed) or
#                                    one media file. Reads the sources and asks the other
#                                    Mac what is already there; changes nothing on either
#                                    side except its own plan file. Exit 3: nothing found,
#                                    64: refused (the reason is on stderr)
#   remote-offload.sh show PLAN_ID   the rows of a plan, tab separated: state, size in
#                                    bytes, path here, path on the other Mac
#   remote-offload.sh plans          every plan: id, creation time, host, rows ready, rows
#                                    recorded as copied, rows removed here
#   remote-offload.sh copy PLAN_ID DIGEST
#                                    copy the ready rows to the other Mac, then compute
#                                    SHA-256 on both sides. Only a file whose two sums are
#                                    equal is written to the record of this plan. Nothing
#                                    is deleted. Refused (64) when the plan file no longer
#                                    has that digest. Exit 2: a file is not in the record
#   remote-offload.sh remove PLAN_ID delete the copy on this Mac of every file in the
#                                    record, when the file here is unchanged since its sum
#                                    was computed and the copy on the other Mac, summed
#                                    again now, still has the recorded SHA-256. Any other
#                                    file is left alone and counts as failed. Exit 2: a
#                                    file failed
#   remote-offload.sh status PLAN_ID where each recorded file stands, tab separated:
#                                    here (present, absent, changed), there (present,
#                                    missing, unknown), size, path here; then counts
#   remote-offload.sh restore PLAN_ID [PATH...]
#                                    copy recorded files back to where they came from (all
#                                    that are absent here, or only the named paths). A
#                                    file is received in a private folder first and put
#                                    in place only when its SHA-256 is the recorded one.
#                                    Never overwrites; the copy on the other Mac stays
#   remote-offload.sh where TEXT     every recorded file whose path here holds TEXT:
#                                    plan, host, here (present, absent, changed), path
#                                    here, path on the other Mac
#
# plan, show, plans, status and where only read. copy sends files to the other Mac, remove
# deletes files here, restore writes files here; what the skill may run, and after which
# confirmation, is decided in plugin/skills/remote-offload/SKILL.md.
#
# Row states of a plan (closed list): ready, conflict, in-cloud-folder, in-package,
# resource-fork, unsafe-name. Only ready rows are ever copied.
#
# The record of a plan is plans/<id>.record.tsv in the configuration folder, one line per
# file: SHA-256, size, stamp (modification time and inode when the sum was computed), path
# here, path on the other Mac. It is written before anything is deleted, and it is what
# restore and where read.
#
# Nothing here parses text that changes with the system language.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="${REMOTE_OFFLOAD_CONFIG:-$HOME/.config/mac-remote-offload}"
PLANS="$CONF/plans"
# The command that reaches the other Mac. BatchMode: a connection that would ask for a
# password fails instead of waiting. Tests put a stand-in here.
SSH="${REMOTE_OFFLOAD_SSH:-ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4}"
RSYNC="${REMOTE_OFFLOAD_RSYNC:-rsync}"
# How much one connection carries during copy, in MB (see copy).
BATCH_MB="${REMOTE_OFFLOAD_BATCH_MB:-8000}"
case "$BATCH_MB" in ""|*[!0-9]*|0*) BATCH_MB=8000 ;; esac

# The file name extensions this tool treats as media. This list is closed; the skill
# prints the same list and tests/test_skill.sh compares the two.
MEDIA_EXT="mp4 mov m4v mkv avi webm mts m2ts mpg mpeg wmv flv 3gp wav aif aiff flac mp3 m4a aac ogg opus wma caf"

STATES="ready conflict in-cloud-folder in-package resource-fork unsafe-name"

TMPD=""
ON_STOP=""
STOP=""
cleanup() { [ -n "$TMPD" ] && rm -rf "$TMPD"; }
trap cleanup EXIT
# A stop (TERM, INT) only sets a mark. The step in hand is finished first, so a file is
# never left deleted here but missing from the files that say so; loops end before the
# next file. The report goes to fd 3, a copy of this script's own stdout: a trap runs with
# the redirections of whatever was running at that moment.
exec 3>&1
trap 'STOP=143' TERM
trap 'STOP=130' INT
stopped() { [ -n "$STOP" ]; }
finish() { # print the report of the subcommand, then leave with the stop's status if any
  [ -n "$ON_STOP" ] && "$ON_STOP" >&3
  if stopped; then cleanup; exit "$STOP"; fi
}
tmpdir() { [ -n "$TMPD" ] || TMPD="$(mktemp -d "${TMPDIR:-/tmp}/remote-offload.XXXXXX")"; }

die() { echo "remote-offload: $1" >&2; exit "${2:-64}"; }

# physical PATH: the path with every symlink resolved, or nothing. Folders and plain
# files only.
physical() {
  if [ -d "$1" ]; then (cd "$1" 2>/dev/null && pwd -P)
  elif [ -f "$1" ] && [ ! -L "$1" ]; then
    local d; d="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" && printf '%s/%s\n' "$d" "$(basename "$1")"
  fi
}
inside() { case "$1/" in "$2/"*) return 0 ;; esac; return 1; }   # PATH ROOT
free_kb() { df -k "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
stamp_of() { stat -f '%z %Fm:%i' "$1" 2>/dev/null; }            # "size mtime:inode"

plan_file() { printf '%s/%s.tsv\n' "$PLANS" "$1"; }
record_file() { printf '%s/%s.record.tsv\n' "$PLANS" "$1"; }
removed_file() { printf '%s/%s.removed.tsv\n' "$PLANS" "$1"; }
digest_of() { shasum -a 256 < "$1" | cut -c1-12; }
header() { sed -n "s/^# $2=//p" "$1" | head -n 1; }   # FILE KEY
valid_id() { case "$1" in ""|*[!0-9A-Za-z-]*) return 1 ;; esac; return 0; }
need_plan() {
  valid_id "${1:-}" || die "not a plan id: ${1:-}"
  [ -f "$(plan_file "$1")" ] || die "no such plan: $1"
}

# there HOST SCRIPT: run SCRIPT in a shell on the other Mac, with this command's stdin.
# SCRIPT never holds a file name: names travel on stdin, one per line. The only text
# put into SCRIPT is the destination folder, which plan allows a small set of characters.
there() { $SSH "$1" "$2"; }

# sums_here LIST OUT / sums_there HOST DEST LIST OUT: "sha256<TAB>path" per readable file.
# LIST holds one path per line (absolute here, relative to DEST there).
sums_here() {
  : > "$2"
  local f s
  while IFS= read -r f; do
    stopped && break
    s="$(shasum -a 256 < "$f" 2>/dev/null | cut -c1-64)"
    [ "${#s}" -eq 64 ] && printf '%s\t%s\n' "$s" "$f" >> "$2"
  done < "$1"
}
# A cut-off answer leaves OUT empty: the last line must be " asked".
sums_there() {
  there "$1" "cd '$2' && { while IFS= read -r p; do s=\$(shasum -a 256 < \"\$p\" 2>/dev/null | cut -c1-64); if [ \${#s} -eq 64 ]; then printf '%s\t%s\n' \"\$s\" \"\$p\"; fi; done; echo ' asked'; }" < "$3" > "$4.raw" 2>/dev/null
  : > "$4"
  [ "$(tail -n 1 "$4.raw" 2>/dev/null)" = " asked" ] || return 1
  grep -vx ' asked' "$4.raw" > "$4"
  return 0
}
# sum_there HOST DEST RELPATH: the SHA-256 of one file there, computed now; nothing when it
# could not be read or the answer was cut off
sum_there() {
  local out
  out="$(printf '%s\n' "$3" | there "$1" "cd '$2' && { IFS= read -r p; shasum -a 256 < \"\$p\" 2>/dev/null | cut -c1-64; echo ' asked'; }" 2>/dev/null)"
  [ "$(printf '%s\n' "$out" | tail -n 1)" = " asked" ] || return 1
  out="$(printf '%s\n' "$out" | head -n 1)"
  [ "${#out}" -eq 64 ] && printf '%s\n' "$out"
}
# on_root HOST DEST: "yes" when the deepest existing parent of DEST is on the startup disk of
# the other Mac, "no" when it is on another disk, nothing when that could not be found out.
# A plan made for an external disk is not run when the disk is unplugged and the same path
# is a plain folder on the startup disk.
on_root() {
  local out
  out="$(there "$1" "d='$2'; while [ ! -d \"\$d\" ] && [ \"\$d\" != / ]; do d=\$(dirname \"\$d\"); done; if [ \"\$(stat -f %d \"\$d\")\" = \"\$(stat -f %d /)\" ]; then echo yes; else echo no; fi; echo ' asked'" < /dev/null 2>/dev/null)"
  [ "$(printf '%s\n' "$out" | tail -n 1)" = " asked" ] || return 1
  printf '%s\n' "$out" | head -n 1
}
# sizes_there HOST DEST LIST OUT: "size<TAB>path" for every listed path that is a file
# there. Succeeds only when the other Mac answered to the end: its last line is " asked",
# which is taken off. A cut-off answer is not "the rest is missing".
sizes_there() {
  there "$1" "cd '$2' && { while IFS= read -r p; do if [ -f \"\$p\" ] && [ ! -L \"\$p\" ]; then printf '%s\t%s\n' \"\$(stat -f %z -- \"\$p\")\" \"\$p\"; fi; done; echo ' asked'; }" < "$3" > "$4.raw" 2>/dev/null
  : > "$4"
  [ "$(tail -n 1 "$4.raw" 2>/dev/null)" = " asked" ] || return 1
  grep -vx ' asked' "$4.raw" > "$4"
  return 0
}

# --- plan -------------------------------------------------------------------------------

plan() {
  local host="" dest="" min_mb=0 src real f rel state size stamp low name
  local sources=() find_ext=() e first=yes id file below=0 total=0 scan_errors=0 answer rfree onroot cr
  while [ $# -gt 0 ]; do
    case "$1" in
      --host) [ $# -ge 2 ] || die "--host needs a name"; host="$2"; shift 2 ;;
      --dest) [ $# -ge 2 ] || die "--dest needs a folder"; dest="$2"; shift 2 ;;
      --min-mb) [ $# -ge 2 ] || die "--min-mb needs a number"; min_mb="$2"; shift 2 ;;
      --) shift; while [ $# -gt 0 ]; do sources+=("$1"); shift; done ;;
      -*) die "unknown option: $1" ;;
      *) sources+=("$1"); shift ;;
    esac
  done
  case "$min_mb" in ""|*[!0-9]*) die "--min-mb needs a whole number: $min_mb" ;; esac
  [ "${#min_mb}" -le 9 ] || die "--min-mb is too large: $min_mb"
  min_mb=$((10#$min_mb))
  [ "${#sources[@]}" -gt 0 ] || die "usage: $0 plan --host HOST --dest DIR [--min-mb N] SOURCE..."
  # Host and destination go into a command line on the other Mac, so only these
  # characters are taken. A name with a space or a quote is refused, not escaped.
  case "$host" in ""|-*|*[!0-9A-Za-z._@-]*) die "refused, --host must be an SSH name made of letters, digits, . _ @ -: $host" ;; esac
  case "$dest" in /*) ;; *) die "refused, --dest must be an absolute folder on the other Mac: $dest" ;; esac
  case "$dest" in *[!0-9A-Za-z._/-]*|*/../*|*/..|*/./*) die "refused, --dest may hold only letters, digits, . _ / -: $dest" ;; esac
  while [ "${dest%/}" != "$dest" ] && [ "$dest" != "/" ]; do dest="${dest%/}"; done
  [ "$dest" != "/" ] || die "refused, --dest is the root of the other Mac"
  tmpdir

  # The other Mac: reachable without a password, the deepest existing parent of the
  # destination writable, and how much space it has.
  answer="$(there "$host" "d='$dest'; while [ ! -d \"\$d\" ] && [ \"\$d\" != / ]; do d=\$(dirname \"\$d\"); done; if [ -w \"\$d\" ]; then echo writable=yes; else echo writable=no; fi; echo free_kb=\$(df -k \"\$d\" | awk 'NR == 2 { print \$4 }'); echo reached=yes" 2>/dev/null)"
  printf '%s\n' "$answer" | grep -qx 'reached=yes' || die "refused, could not reach $host over SSH without a password"
  printf '%s\n' "$answer" | grep -qx 'writable=yes' || die "refused, the destination cannot be written on $host: $dest"
  rfree="$(printf '%s\n' "$answer" | sed -n 's/^free_kb=//p' | head -n 1)"
  case "$rfree" in ""|*[!0-9]*) rfree=unknown ;; esac
  onroot="$(on_root "$host" "$dest")" || die "refused, could not find out which disk the destination is on"
  cr="$(printf '\r')"

  for e in $MEDIA_EXT; do
    [ "$first" = yes ] && first=no || find_ext+=(-o)
    find_ext+=(-iname "*.$e")
  done

  : > "$TMPD/found"; : > "$TMPD/find-err"
  for src in "${sources[@]}"; do
    case "$src" in *'
'*) die "refused, a source name holds a newline" ;; esac
    while [ "${src%/}" != "$src" ] && [ "$src" != "/" ]; do src="${src%/}"; done
    [ -L "$src" ] && die "refused, the source is a symlink: $src"
    real="$(physical "$src")"
    [ -n "$real" ] || die "not a folder or plain file: $src"
    [ "$real" -ef "$src" ] || die "refused, the source could not be resolved to itself: $src"
    if [ -d "$real" ]; then
      find -x "$real" -type f \( "${find_ext[@]}" \) -print0 2>>"$TMPD/find-err" >> "$TMPD/found"
    else
      name="$(basename "$real")"
      low="$(printf '%s' "${name##*.}" | tr '[:upper:]' '[:lower:]')"
      case " $MEDIA_EXT " in *" $low "*) ;; *) die "refused, not a media file by its extension: $src" ;; esac
      case "$name" in *.*) ;; *) die "refused, not a media file by its extension: $src" ;; esac
      printf '%s\0' "$real" >> "$TMPD/found"
    fi
  done
  scan_errors="$(grep -c . "$TMPD/find-err")"

  # rows: state, size, stamp, path here, path there. The path there is the destination
  # followed by the whole path here, so two files never meet and the origin can be read
  # off the other Mac as well.
  local cloud_storage mobile; cloud_storage="$(physical "$HOME/Library/CloudStorage")"; mobile="$(physical "$HOME/Library/Mobile Documents")"
  : > "$TMPD/rows"; : > "$TMPD/check"; : > "$TMPD/seen"
  while IFS= read -r -d '' f; do
    case "$f" in *'
'*|*'	'*|*'\'*|*"$cr"*) printf 'unsafe-name\t0\t0\t%s\t-\n' "$(printf '%s' "$f" | tr '\n\t' '??')" >> "$TMPD/rows"; continue ;; esac
    grep -Fxq -- "$f" "$TMPD/seen" && continue      # the same file named twice
    printf '%s\n' "$f" >> "$TMPD/seen"
    set -- $(stamp_of "$f")
    size="${1:-0}"; stamp="${2:-0}"
    if [ "$size" -lt "$((min_mb * 1000000))" ]; then below=$((below + 1)); continue; fi
    state=ready
    if { [ -n "$cloud_storage" ] && inside "$f" "$cloud_storage"; } || { [ -n "$mobile" ] && inside "$f" "$mobile"; }; then state=in-cloud-folder
    # A resource fork is part of the file that neither the transfer nor the sums cover.
    elif [ -s "$f/..namedfork/rsrc" ]; then state=resource-fork; fi
    [ "$state" = ready ] && printf '%s\n' "$f" >> "$TMPD/check"
    printf '%s\t%s\t%s\t%s\t%s\n' "$state" "$size" "$stamp" "$f" "$dest$f" >> "$TMPD/rows"
  done < "$TMPD/found"
  [ -s "$TMPD/rows" ] || { echo "plan: no media file found (below --min-mb: $below, folders that could not be read: $scan_errors)" >&2; return 3; }

  # in-package: a file inside a file package (an editing library, an app). A file the
  # helper did not answer for is treated the same way: not copied.
  : > "$TMPD/pkg"
  if [ -s "$TMPD/check" ]; then
    if [ -n "${REMOTE_OFFLOAD_PACKAGE:-}" ]; then "$REMOTE_OFFLOAD_PACKAGE" < "$TMPD/check" > "$TMPD/pkg" 2>/dev/null
    else osascript -l JavaScript "$HERE/package.js" < "$TMPD/check" > "$TMPD/pkg" 2>/dev/null; fi
  fi
  # conflict: something is already at the path on the other Mac. Not overwritten.
  awk -F'\t' '$1 == "ready" { print substr($4, 2) }' "$TMPD/rows" > "$TMPD/rel"
  : > "$TMPD/taken"
  if [ -s "$TMPD/rel" ]; then
    there "$host" "if cd '$dest' 2>/dev/null; then while IFS= read -r p; do if [ -e \"\$p\" ] || [ -L \"\$p\" ]; then printf '%s\n' \"\$p\"; fi; done; fi; echo ' asked'" < "$TMPD/rel" > "$TMPD/taken-raw" 2>/dev/null
    # " asked" ends every answer, also when the folder is not there yet. No answer, or a
    # cut-off one, is not "nothing there".
    [ "$(tail -n 1 "$TMPD/taken-raw" 2>/dev/null)" = " asked" ] || die "refused, could not find out what is already on $host"
    grep -vx ' asked' "$TMPD/taken-raw" > "$TMPD/taken"
  fi
  # FILENAME, not NR == FNR: either list can be empty.
  awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] { if ($1 == "no") free[substr($0, 4)] = 1; next }
    FILENAME == ARGV[2] { taken["/" $0] = 1; next }
    $1 == "ready" { if (!($4 in free)) $1 = "in-package"; else if ($4 in taken) $1 = "conflict" } { print }' \
    "$TMPD/pkg" "$TMPD/taken" "$TMPD/rows" > "$TMPD/final"

  mkdir -p "$PLANS" || die "cannot create $PLANS" 2
  id="$(date +%Y%m%d-%H%M%S)-$$"
  file="$(plan_file "$id")"
  {
    echo "# remote-offload plan 1"
    echo "# id=$id"
    echo "# created=$(date +%Y-%m-%dT%H:%M:%S%z)"
    echo "# host=$host"
    echo "# dest=$dest"
    echo "# dest_on_startup_disk=$onroot"
    echo "# min_mb=$min_mb"
    cat "$TMPD/final"
  } > "$file" || die "cannot write $file" 2

  total="$(awk -F'\t' '$1 == "ready" { n += $2 } END { printf "%d\n", n }' "$TMPD/final")"
  echo "plan_id=$id"
  echo "plan_digest=$(digest_of "$file")"
  echo "host=$host"
  echo "dest=$dest"
  for state in $STATES; do
    echo "rows_$(printf '%s' "$state" | tr - _)=$(awk -F'\t' -v s="$state" '$1 == s { n++ } END { print n + 0 }' "$TMPD/final")"
  done
  echo "bytes_ready=$total"
  echo "below_min=$below"
  echo "scan_errors=$scan_errors"
  echo "free_kb_here=$(free_kb "$HOME")"
  echo "free_kb_there=$rfree"
  if [ "$rfree" = unknown ]; then echo "space_enough=unknown"
  elif [ "$((total / 1024))" -lt "$rfree" ]; then echo "space_enough=yes"
  else echo "space_enough=no"; fi
}

show() {
  need_plan "${1:-}"
  grep -v '^#' "$(plan_file "$1")" | awk -F'\t' -v OFS='\t' '{ print $1, $2, $4, $5 }'
}

lines_of() { [ -f "$1" ] && awk 'END { print NR }' "$1" || echo 0; }

plans() {
  local f id
  [ -d "$PLANS" ] || return 0
  for f in "$PLANS"/*.tsv; do
    [ -f "$f" ] || continue
    case "$f" in *.record.tsv|*.removed.tsv) continue ;; esac
    id="$(basename "$f" .tsv)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$(header "$f" created)" "$(header "$f" host)" \
      "$(grep -v '^#' "$f" | awk -F'\t' '$1 == "ready" { n++ } END { print n + 0 }')" \
      "$(lines_of "$(record_file "$id")")" "$(lines_of "$(removed_file "$id")")"
  done
}

# load_plan ID [DIGEST]: copy the plan to $TMPD/plan (the copy that is checked is the copy
# that is run) and set HOST and DEST from it
HOST=""; DEST=""
load_plan() {
  need_plan "$1"
  tmpdir
  cp "$(plan_file "$1")" "$TMPD/plan" || die "cannot read plan $1" 2
  if [ $# -ge 2 ]; then
    [ -n "$2" ] || die "the plan's digest is needed"
    [ "$(digest_of "$TMPD/plan")" = "$2" ] || die "refused, plan $1 does not have digest $2: make a new plan and confirm it again"
  fi
  HOST="$(header "$TMPD/plan" host)"; DEST="$(header "$TMPD/plan" dest)"
  case "$HOST" in ""|-*|*[!0-9A-Za-z._@-]*) die "refused, the plan's host is not a plain SSH name" ;; esac
  case "$DEST" in /*) ;; *) die "refused, the plan's destination is not absolute" ;; esac
  case "$DEST" in *[!0-9A-Za-z._/-]*|*/../*|*/..|/) die "refused, the plan's destination holds other characters than letters, digits, . _ / -" ;; esac
}

# same_disk: 0 when the destination is still on the kind of disk it was on when the plan
# was made (the startup disk of the other Mac, or another one)
same_disk() {
  local was now
  was="$(header "$TMPD/plan" dest_on_startup_disk)"
  now="$(on_root "$HOST" "$DEST")" || return 1
  [ -n "$was" ] && [ "$was" = "$now" ]
}

# --- copy -------------------------------------------------------------------------------

C_LISTED=0; C_DONE=0; C_ALREADY=0; C_NOT_READY=0; C_BYTES=0
copy_report() {
  echo "copy_recorded=$C_DONE"
  echo "copy_failed=$((C_LISTED - C_DONE))"
  echo "copy_already=$C_ALREADY"
  echo "copy_not_ready=$C_NOT_READY"
  echo "recorded_bytes=$C_BYTES"
}

copy() {
  local id="${1:-}" record state size stamp src dst now try rc brc a b n acc i
  load_plan "$id" "${2:-}"
  same_disk || die "refused, the destination on $HOST is not on the disk it was on when the plan was made (unplugged?), or that could not be found out" 2
  record="$(record_file "$id")"
  touch "$record" || die "cannot write $record" 2
  ON_STOP=copy_report

  # to do: ready rows that are not in the record yet and are still the planned file
  : > "$TMPD/todo"; : > "$TMPD/todo0"; : > "$TMPD/todo-rows"
  while IFS='	' read -r state size stamp src dst; do
    case "$state" in "#"*|"") continue ;; esac
    if [ "$state" != ready ]; then C_NOT_READY=$((C_NOT_READY + 1)); continue; fi
    if P="$src" awk -F'\t' '$4 == ENVIRON["P"] { found = 1 } END { exit !found }' "$record"; then C_ALREADY=$((C_ALREADY + 1)); continue; fi
    C_LISTED=$((C_LISTED + 1))
    now="$(stamp_of "$src")"
    if [ ! -f "$src" ] || [ -L "$src" ] || [ "$now" != "$size $stamp" ] || [ "$(physical "$src")" != "$src" ]; then
      echo "copy: not copied, the file changed since the plan or is not where its path says: $src" >&2; continue
    fi
    printf '%s\n' "${src#/}" >> "$TMPD/todo"
    printf '%s\0' "${src#/}" >> "$TMPD/todo0"
    printf '%s\t%s\t%s\t%s\n' "$size" "$stamp" "$src" "$dst" >> "$TMPD/todo-rows"
  done < "$TMPD/plan"

  if [ -s "$TMPD/todo" ] && ! stopped; then
    # The destination folder is made for this user only when it is not there yet.
    there "$HOST" "[ -d '$DEST' ] || mkdir -p -m 700 '$DEST'" < /dev/null 2>/dev/null || die "could not create the destination on $HOST: $DEST" 2
    # --ignore-existing: never overwrite a file on the other Mac. Paths are relative to /
    # and separated by NUL (--from0), so no character of a name ends a path. -tp -O, not
    # -a: no recursion (only the listed files), no links, no owner or group, and the times
    # of folders are left alone. A broken connection is tried again; the files that
    # arrived whole are skipped the next time.
    # The list is sent in batches of about BATCH_MB, each over its own connection: a long
    # connection was seen to break after some 20 GB (twice, macOS 27.4 to 27.3), and a
    # short one that breaks loses little. A file larger than a batch goes alone. A batch
    # that fails is tried three times; then the next batch is tried all the same.
    n=0; acc=0; rc=0; : > "$TMPD/batch.0"
    while IFS='	' read -r size stamp src dst; do
      if [ "$acc" -gt 0 ] && [ "$((acc + size))" -gt "$((BATCH_MB * 1000000))" ]; then n=$((n + 1)); acc=0; : > "$TMPD/batch.$n"; fi
      printf '%s\0' "${src#/}" >> "$TMPD/batch.$n"; acc=$((acc + size))
    done < "$TMPD/todo-rows"
    i=0
    while [ "$i" -le "$n" ] && ! stopped; do
      try=0; brc=1
      while [ "$brc" -ne 0 ] && [ "$try" -lt 3 ] && ! stopped; do
        try=$((try + 1))
        [ "$try" -gt 1 ] && { echo "copy: batch $((i + 1)) of $((n + 1)) ended with an error, attempt $try of 3" >&2; sleep 5; }
        $RSYNC -tp -O --no-links --ignore-existing --from0 --files-from="$TMPD/batch.$i" -e "$SSH" / "$HOST:$DEST/" >&2; brc=$?
      done
      [ "$brc" -eq 0 ] || rc=1
      i=$((i + 1))
    done
    [ "$rc" -eq 0 ] || echo "copy: the transfer did not finish; only files whose sums are equal are recorded" >&2
  fi

  if [ -s "$TMPD/todo" ] && ! stopped; then
    # Sums are computed only for files that arrived whole (a file of the same size is
    # there); a file that did not arrive is not worth reading from end to end.
    sizes_there "$HOST" "$DEST" "$TMPD/todo" "$TMPD/arrived" || : > "$TMPD/arrived"
    awk -F'\t' 'FILENAME == ARGV[1] { sz["/" $2] = $1; next } ($3 in sz) && sz[$3] == $1 { print $3 }' "$TMPD/arrived" "$TMPD/todo-rows" > "$TMPD/abs"
    sed 's|^/||' "$TMPD/abs" > "$TMPD/abs-rel"
    : > "$TMPD/sum-here"; : > "$TMPD/sum-there"
    [ -s "$TMPD/abs" ] && sums_here "$TMPD/abs" "$TMPD/sum-here"
    [ -s "$TMPD/abs" ] && ! stopped && { sums_there "$HOST" "$DEST" "$TMPD/abs-rel" "$TMPD/sum-there" || echo "copy: the other Mac did not answer to the end when asked for the sums" >&2; }
    # A file enters the record when both sums exist and are equal, and it is still the
    # file whose sum was computed (same size, time and inode as planned).
    while IFS='	' read -r size stamp src dst; do
      stopped && break
      now="$(stamp_of "$src")"
      [ "$now" = "$size $stamp" ] || { echo "copy: not recorded, the file changed while it was copied: $src" >&2; continue; }
      a="$(P="$src" awk -F'\t' '$2 == ENVIRON["P"] { print $1; exit }' "$TMPD/sum-here")"
      b="$(P="${src#/}" awk -F'\t' '$2 == ENVIRON["P"] { print $1; exit }' "$TMPD/sum-there")"
      if [ "${#a}" -ne 64 ] || [ "$a" != "$b" ]; then
        echo "copy: not recorded, the two copies do not have the same SHA-256 (or one could not be read): $src" >&2; continue
      fi
      if printf '%s\t%s\t%s\t%s\t%s\n' "$a" "$size" "$stamp" "$src" "$dst" >> "$record"; then
        C_DONE=$((C_DONE + 1)); C_BYTES=$((C_BYTES + size))
      else
        echo "copy: COPIED BUT NOT RECORDED: $src" >&2
      fi
    done < "$TMPD/todo-rows"
  fi
  sync    # the record is on disk before anything can be deleted
  finish
  [ "$C_LISTED" -eq "$C_DONE" ] || return 2
}

# --- status -----------------------------------------------------------------------------

# read_state ID OUT: "here<TAB>there<TAB>size<TAB>path here<TAB>path there<TAB>sha<TAB>stamp"
# per recorded file. here: present (unchanged since its sum), changed, absent. there:
# present (a file of the recorded size), missing, unknown (the other Mac gave no answer).
read_state() {
  local record sha size stamp src dst here; record="$(record_file "$1")"
  : > "$2"
  [ -s "$record" ] || return 0
  awk -F'\t' '{ print substr($4, 2) }' "$record" > "$TMPD/rel-all"
  rm -f "$TMPD/there-ok"; : > "$TMPD/sizes"
  same_disk && sizes_there "$HOST" "$DEST" "$TMPD/rel-all" "$TMPD/sizes" && : > "$TMPD/there-ok"
  while IFS='	' read -r sha size stamp src dst; do
    if [ ! -e "$src" ] && [ ! -L "$src" ]; then here=absent
    elif [ "$(stamp_of "$src")" = "$size $stamp" ] && [ ! -L "$src" ]; then here=present
    else here=changed; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$here" "$size" "$src" "$dst" "$sha" "$stamp"
  done < "$record" > "$TMPD/here"
  awk -F'\t' -v OFS='\t' -v ok="$([ -f "$TMPD/there-ok" ] && echo yes || echo no)" '
    FILENAME == ARGV[1] { sz["/" $2] = $1; next }
    { t = (ok != "yes") ? "unknown" : (($3 in sz) && sz[$3] == $2 ? "present" : "missing"); print $1, t, $2, $3, $4, $5, $6 }' \
    "$TMPD/sizes" "$TMPD/here" > "$2"
}

status() {
  load_plan "${1:-}"
  read_state "$1" "$TMPD/state"
  cut -f1-4 "$TMPD/state"
  for s in present changed absent; do echo "here_$s=$(awk -F'\t' -v s="$s" '$1 == s { n++ } END { print n + 0 }' "$TMPD/state")"; done
  for s in present missing unknown; do echo "there_$s=$(awk -F'\t' -v s="$s" '$2 == s { n++ } END { print n + 0 }' "$TMPD/state")"; done
  echo "bytes_here=$(awk -F'\t' '$1 != "absent" { n += $3 } END { printf "%d\n", n }' "$TMPD/state")"
  echo "only_here=$(awk -F'\t' '$1 != "absent" && $2 != "present" { n++ } END { print n + 0 }' "$TMPD/state")"
  echo "nowhere=$(awk -F'\t' '$1 == "absent" && $2 == "missing" { n++ } END { print n + 0 }' "$TMPD/state")"
}

# --- remove -----------------------------------------------------------------------------

R_DONE=0; R_FAILED=0; R_ALREADY=0; R_BYTES=0; R_BEFORE=""
remove_report() {
  echo "remove_done=$R_DONE"
  echo "remove_failed=$R_FAILED"
  echo "remove_already=$R_ALREADY"
  echo "removed_bytes=$R_BYTES"
  echo "free_kb_before=$R_BEFORE"
  echo "free_kb_after=$(free_kb "$HOME")"
}

remove() {
  local id="${1:-}" here there size src dst sha stamp gone now
  load_plan "$id"
  gone="$(removed_file "$id")"
  touch "$gone" || die "cannot write $gone" 2
  R_BEFORE="$(free_kb "$HOME")"
  ON_STOP=remove_report
  read_state "$id" "$TMPD/state"
  while IFS='	' read -r here there size src dst sha stamp; do
    stopped && break
    if [ "$here" = absent ]; then R_ALREADY=$((R_ALREADY + 1)); continue; fi
    # Deleted only when: the record holds its sum (it is a line of the record), the file
    # here is unchanged since that sum was computed, and the other Mac just answered that
    # its copy is there, with the recorded size and the recorded sum.
    if [ "$here" != present ] || [ "$there" != present ] || [ "${#sha}" -ne 64 ]; then
      echo "remove: left alone (here: $here, on the other Mac: $there): $src" >&2
      R_FAILED=$((R_FAILED + 1)); continue
    fi
    # The copy on the other Mac is summed again now, this file only, right before this
    # file is deleted: a copy that went bad since it was recorded, with its size
    # unchanged, must not cost the good copy here. No answer means not deleted.
    now="$(sum_there "$HOST" "$DEST" "${src#/}")"
    if [ "$now" != "$sha" ]; then
      echo "remove: left alone, the copy on the other Mac no longer has the recorded SHA-256 (or could not be read): $src" >&2
      R_FAILED=$((R_FAILED + 1)); continue
    fi
    # Still the recorded file, at the place its path says (no symlink on the way).
    if [ "$(stamp_of "$src")" != "$size $stamp" ] || [ ! -f "$src" ] || [ -L "$src" ] || [ "$(physical "$src")" != "$src" ]; then
      echo "remove: left alone, the file changed or is not where its path says: $src" >&2
      R_FAILED=$((R_FAILED + 1)); continue
    fi
    if rm -f -- "$src" 2>/dev/null && [ ! -e "$src" ]; then
      R_DONE=$((R_DONE + 1)); R_BYTES=$((R_BYTES + size))
      printf '%s\t%s\t%s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$size" "$src" >> "$gone"
    else
      echo "remove: could not delete: $src" >&2; R_FAILED=$((R_FAILED + 1))
    fi
  done < "$TMPD/state"
  finish
  [ "$R_FAILED" -eq 0 ] || return 2
}

# --- restore ----------------------------------------------------------------------------

B_LISTED=0; B_DONE=0; B_PRESENT=0; B_BYTES=0
restore_report() {
  echo "restore_done=$B_DONE"
  echo "restore_failed=$((B_LISTED - B_DONE))"
  echo "restore_present=$B_PRESENT"
  echo "restored_bytes=$B_BYTES"
}

restore() {
  local id="${1:-}" record sha size stamp src dst need=0 p want stage got dir
  load_plan "$id"; shift
  record="$(record_file "$id")"
  [ -s "$record" ] || die "plan $id has no record of copied files"
  : > "$TMPD/want"
  for p; do printf '%s\n' "$p" >> "$TMPD/want"; done
  ON_STOP=restore_report
  : > "$TMPD/back"; : > "$TMPD/back-rows"
  while IFS='	' read -r sha size stamp src dst; do
    case "$size" in ""|*[!0-9]*) continue ;; esac
    case "$src" in /*) ;; *) continue ;; esac
    if [ -s "$TMPD/want" ] && ! grep -Fxq -- "$src" "$TMPD/want"; then continue; fi
    if [ -e "$src" ] || [ -L "$src" ]; then B_PRESENT=$((B_PRESENT + 1)); continue; fi
    B_LISTED=$((B_LISTED + 1)); need=$((need + size))
    printf '%s\0' "${src#/}" >> "$TMPD/back"
    printf '%s\t%s\t%s\n' "$sha" "$size" "$src" >> "$TMPD/back-rows"
  done < "$record"
  if [ -s "$TMPD/want" ]; then
    while IFS= read -r want; do
      P="$want" awk -F'\t' '$4 == ENVIRON["P"] { found = 1 } END { exit !found }' "$record" || die "not in the record of plan $id: $want"
    done < "$TMPD/want"
  fi
  if [ -s "$TMPD/back" ]; then
    [ "$((need / 1024))" -lt "$(free_kb "$HOME")" ] || die "refused, not enough space here to bring back $need bytes" 2
    same_disk || die "refused, the destination on $HOST is not on the disk it was on when the plan was made (unplugged?), or that could not be found out" 2
    # What the other Mac sends is received in a private folder of this tool, never
    # straight into place, and links are not taken (--no-links). -t, not -a: no owner,
    # group or permissions come along. A file goes to where it came from only when it is
    # a plain file with the recorded SHA-256, the folder it goes into is where its path
    # says, and nothing is there (mv -n). Everything else stays in the staging folder,
    # which is removed.
    stage="$CONF/staging.$$"
    rm -rf "$stage"; mkdir -p -m 700 "$stage" || die "cannot create $stage" 2
    # Only files that are on the other Mac now are asked for: the rsync that ships with
    # macOS gives up on the whole list when one listed file is missing.
    cut -f3 "$TMPD/back-rows" | sed 's|^/||' > "$TMPD/back-rel"
    sizes_there "$HOST" "$DEST" "$TMPD/back-rel" "$TMPD/back-there" || die "could not find out which files are on $HOST" 2
    cut -f2 "$TMPD/back-there" | tr '\n' '\0' > "$TMPD/back"
    if [ -s "$TMPD/back" ]; then
      $RSYNC -t --no-links --from0 --files-from="$TMPD/back" -e "$SSH" "$HOST:$DEST/" "$stage/" >&2 ||
        echo "restore: the transfer ended with an error; only files whose sums match the record count" >&2
    fi
    while IFS='	' read -r sha size src; do
      stopped && break
      got="$stage$src"; dir="$(dirname "$src")"
      if [ ! -f "$got" ] || [ -L "$got" ] || [ "$(shasum -a 256 < "$got" | cut -c1-64)" != "$sha" ]; then
        echo "restore: not the recorded file (missing on the other Mac, or another SHA-256): $src" >&2; continue
      fi
      if ! mkdir -p "$dir" 2>/dev/null || [ "$(physical "$dir")" != "$dir" ]; then
        echo "restore: the folder it came from is not where its path says: $src" >&2; continue
      fi
      # Nothing may be there now: mv would put the file inside a folder of that name.
      if [ -e "$src" ] || [ -L "$src" ]; then echo "restore: something is there now, not overwritten: $src" >&2; continue; fi
      mv -n "$got" "$src" 2>/dev/null
      if [ -f "$src" ] && [ ! -L "$src" ] && [ ! -e "$got" ]; then
        B_DONE=$((B_DONE + 1)); B_BYTES=$((B_BYTES + size))
      else
        echo "restore: could not put it back (something is there now): $src" >&2
      fi
    done < "$TMPD/back-rows"
    rm -rf "$stage"
  fi
  finish
  [ "$B_LISTED" -eq "$B_DONE" ] || return 2
}

# --- where ------------------------------------------------------------------------------

where() {
  local text="${1:-}" f id sha size stamp src dst here n=0
  [ -n "$text" ] || die "usage: $0 where TEXT"
  [ -d "$PLANS" ] || return 3
  for f in "$PLANS"/*.record.tsv; do
    [ -f "$f" ] || continue
    id="$(basename "$f" .record.tsv)"
    while IFS='	' read -r sha size stamp src dst; do
      case "$src" in *"$text"*) ;; *) continue ;; esac
      if [ ! -e "$src" ] && [ ! -L "$src" ]; then here=absent
      elif [ "$(stamp_of "$src")" = "$size $stamp" ]; then here=present
      else here=changed; fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$(header "$(plan_file "$id")" host)" "$here" "$src" "$dst"; n=$((n + 1))
    done < "$f"
  done
  [ "$n" -gt 0 ] || return 3
}

case "${1:-}" in
  plan) shift; plan "$@"; exit $? ;;
  show) show "${2:-}"; exit $? ;;
  plans) plans; exit $? ;;
  copy) copy "${2:-}" "${3:-}"; exit $? ;;
  status) status "${2:-}"; exit $? ;;
  remove) remove "${2:-}"; exit $? ;;
  restore) shift; restore "$@"; exit $? ;;
  where) where "${2:-}"; exit $? ;;
  extensions) echo "$MEDIA_EXT"; exit 0 ;;
  *) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
esac
