#!/bin/bash
# test_skill — static checks that keep SKILL.md and the script from drifting apart: the
# closed lists the skill states are the ones the script implements.
set -u
cd "$(dirname "$0")/.." || exit 2
S=plugin/skills/remote-offload/SKILL.md
T=plugin/scripts/remote-offload.sh
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }

table_rows() {
  awk -v h="$1" 'index($0, h) == 1 { on = 1; next } on && /^##+ / { exit } on && /^\| [0-9]+ \|/ { n++ } END { print n + 0 }' "$S"
}
heading_count() {
  case "$(grep -m1 "^$1" "$S")" in *只有這一*) echo 1;; *只有這兩*|*只有這二*) echo 2;; *只有這三*) echo 3;; *只有這四*) echo 4;; *只有這五*) echo 5;; *只有這六*) echo 6;; *只有這七*) echo 7;; *只有這八*) echo 8;; *) echo "?";; esac
}
section() { awk -v h="$1" 'index($0, h) == 1 { on = 1; next } on && /^##+ / { exit } on { print }' "$S"; }

# every closed table has as many rows as its heading says
for h in "### 這個 skill 的動作" "### 什麼時候要先釐清" "### 直接做" "### 先問" "### 只說明步驟"; do
  rows="$(table_rows "$h")"; want="$(heading_count "$h")"
  [ "$rows" = "$want" ] && ok || bad "$h: heading says $want, table has $rows rows"
done
[ "$(section '### 不做' | grep -c '^- 不')" = 6 ] && section '### 不做' | grep -q '一共六項' && ok || bad "the never list does not have the six items it states"

# the actions table names exactly the script's subcommands (extensions is for this test)
script_cmds="$(sed -n '/^case "\${1:-}" in/,/^esac/p' "$T" | sed -n 's/^  \([a-z]*\)) .*/\1/p' | grep -v '^extensions$' | sort | tr '\n' ' ')"
skill_cmds="$(section '### 這個 skill 的動作' | sed -n 's/^| [0-9]* | `\([a-z]*\)` .*/\1/p' | sort | tr '\n' ' ')"
[ -n "$script_cmds" ] && [ "$script_cmds" = "$skill_cmds" ] && ok || bad "subcommands: script has '$script_cmds', skill has '$skill_cmds'"

# copy and remove take the confirm branch, restore is asked first; all three are in the asked-first table
acts="$(section '### 這個 skill 的動作')"
[ "$(printf '%s\n' "$acts" | grep -c '先確認')" = 2 ] && printf '%s\n' "$acts" | grep '先確認' | grep -q '`copy`' && printf '%s\n' "$acts" | grep '先確認' | grep -q '`remove`' && ok || bad "copy and remove are not the two confirmed actions"
printf '%s\n' "$acts" | grep '`restore`' | grep -q '先問' && ok || bad "restore is not asked first"
for c in 'remote-offload.sh copy <plan_id> <plan_digest>' 'remote-offload.sh remove <plan_id>' 'remote-offload.sh restore <plan_id>'; do
  section '### 先問' | grep -qF "$c" && ok || bad "the asked-first table lacks: $c"
done
grep -q '沒有「請求本身就是確認」的動作' "$S" && ok || bad "the skill does not say that no request confirms itself"

# the media extensions the skill lists are the script's list, in the same order
script_ext="$(/bin/bash "$T" extensions)"
skill_ext="$(grep -m1 '副檔名清單是封閉的' "$S" | sed 's/.*副檔名清單是封閉的：//; s/。.*//' | grep -o '`[a-z0-9]*`' | tr -d '`' | tr '\n' ' ' | sed 's/ $//')"
[ "$script_ext" = "$skill_ext" ] && ok || bad "extensions: script '$script_ext', skill '$skill_ext'"

# every row state of the script has a place in the skill
for st in $(sed -n 's/^STATES="\(.*\)"$/\1/p' "$T"); do
  [ "$st" = ready ] && continue
  section '### 只說明步驟' | grep -q "\`$st\`" && ok || bad "row state $st has no row among the things left to the user"
done
# the states status prints are the ones the skill explains
for st in present changed absent missing unknown; do
  section '## Step 4' | grep -q "\`$st\`" && ok || bad "status state $st is not explained in Step 4"
done
for k in only_here nowhere; do
  section '## Step 4' | grep -q "^| \`$k\` " && grep -q "echo \"$k=" "$T" && ok || bad "count $k is not in both the script and Step 4"
done

# the two bottom lines are stated, and the confirmation and report formats carry the residue line
grep -q '沒有比對出相同 SHA-256 的檔案，不刪本機那一份' "$S" && ok || bad "the first bottom line is missing"
grep -q '刪除之前，那個檔案的原始路徑已經寫進本機的搬移紀錄' "$S" && ok || bad "the second bottom line is missing"
section '### 確認格式' | grep -q '這份計畫沒有涵蓋、要你自己確認的：' && ok || bad "the confirmation format has no residue line"
section '### 回報格式' | grep -q '這份計畫沒有涵蓋、要你自己確認的：' && ok || bad "the report format has no residue line"
section '### 回報格式' | grep -q 'record.tsv' && ok || bad "the report format does not name the record"
section '### 確認格式' | grep -q '計畫：<plan_id>（摘要值 <plan_digest>）' && ok || bad "the confirmation format does not show the plan id and digest"
[ "$(section '### 殘餘' | grep -c '^[0-9]\. ')" = 4 ] && section '### 殘餘' | grep -q '下面四項每次都寫' && ok || bad "the residue list does not have the four items it states"

# what the skill says remove requires is what the script checks
[ "$(section '## Step 4' | grep -c '^[0-9]\. ')" = 3 ] && ok || bad "Step 4 does not list three conditions"
grep -q 'now="$(sum_there "$HOST" "$DEST" "${src#/}")"' "$T" && ok || bad "remove no longer sums each copy on the other Mac again"
grep -q '"$here" != present ] || \[ "$there" != present ]' "$T" && ok || bad "remove no longer requires present on both sides"

# the task table has five rows and the confirmation step is marked
[ "$(section '## Step 0' | grep -c '^| [0-9] |')" = 5 ] && ok || bad "Step 0 does not list five tasks"
section '## Step 0' | grep -q '^| 2 | ⚠️ 列出確認格式，等使用者回覆 |' && ok || bad "task 2 is not the confirmation"

echo "test_skill: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
