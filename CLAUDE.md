# CLAUDE.md

MacHelpdesk 系列的遠端搬移工具。整個系列共用的規則（公開 repo 不寫任何人的環境、只寫實測過的行為、會改設定的動作寫明界線、`/bin/bash` 3.2 相容、Git 流程）在 umbrella repo `MacHelpdesk/mac-helpdesk` 的 CLAUDE.md，這裡不重抄。

## 狀態

0.1.1。需求在 MacHelpdesk/mac-helpdesk#27。

## 範圍

封閉列舉，只有這三件事，不得依性質相似類推第四件：

1. 把影音檔經 SSH 複製到另一台 Mac 的一個資料夾，並比對兩邊的 SHA-256。
2. 刪除搬移紀錄裡的檔案在這台 Mac 的那一份。
3. 照搬移紀錄把檔案複製回原本的路徑。

目的地是 iCloud 雲碟用 `mac-icloud-offload`。另一台機器不是 Mac、要輸入密碼的連線、雲端服務、刪除或整理另一台 Mac 上的檔案、同步（兩邊都留著並保持一致）都不做；要加其中任何一項，先在 umbrella repo 開 issue，並先在實機驗證。

## 兩條底線

- **沒有比對出相同 SHA-256 的檔案，不刪本機那一份。** 檔案要進搬移紀錄，兩邊的 SHA-256 得相同；`remove` 只讀搬移紀錄，刪除前再算一次另一台 Mac 上那一份。
- **刪除之前，原始路徑已經在本機的搬移紀錄裡。** `plans/<編號>.record.tsv` 是搬走的檔案唯一寫著原始路徑的地方。任何改動都不能讓 `remove` 在寫紀錄之前執行，也不要加會刪除或改寫這個檔案的子命令。

## 這個工具特有的

- **檔名不進指令列。** 在另一台 Mac 上執行的指令只含目的地資料夾，檔名一律從 stdin 傳，一行一個。所以 `--host` 與 `--dest` 只接受一小組字元，含空白或引號就拒絕，不加跳脫；`copy`、`remove`、`status`、`restore` 從計畫檔讀回這兩個值時再檢查一次（計畫檔可能被改過）。路徑含 tab、換行、CR 或反斜線的檔案列為 `unsafe-name`。
- **沒有回答不等於沒有。** 問另一台 Mac 的每一段指令最後都印一行 ` asked`；沒有這一行的回答當成沒回答。`remove` 在沒回答時一個檔案都不刪。
- **`remove` 逐檔重算另一台 Mac 上那一份的 SHA-256**（`sum_there`），算完一個刪一個。不要改回整批先算：整批算要很久，先算好的答案到刪除時已經舊了。
- **計畫記下目的地在不在另一台 Mac 的內建磁碟上**（`dest_on_startup_disk`），`copy`、`status`、`remove`、`restore` 都再問一次、要相同。外接碟被拔掉後，同一個路徑可能是內建磁碟上的普通資料夾。
- **`copy` 分批傳**（`REMOTE_OFFLOAD_BATCH_MB`，預設 8000），每批一條新連線。實跑 303 GB 時，單一條連線傳到約 20 GB 就斷，十幾次都是；原因沒查出來（排除了 SSH 重新協商金鑰、線路中斷、另一台 Mac 重開機）。不要改回單一連線。
- **清單用 NUL 分隔交給 rsync**（`--from0`），不帶 `-r`：只傳列出的檔案，檔名裡沒有任何字元能結束一個路徑。
- **迴圈的最後一個指令會決定 SSH 的結束碼。** 寫成 `[ -f … ] && printf …` 時，最後一個檔案不存在就整段失敗。用 `if … fi`，並以結尾記號判斷有沒有答完。寫第一版時踩過。
- **兩種 rsync 都要過測試。** macOS 內建的是 openrsync，很多人另外裝了 rsync 3.x，兩者行為不同（例如清單裡有檔案不存在時，openrsync 整批放棄）。本機跑測試時兩種都跑：`PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash tests/test_flow.sh` 是內建的那個。不要讓程式依賴「rsync 會略過不存在的檔案」。
- **不用 `rsync -a`。** 複製過去用 `-tp -O --no-links`，搬回來用 `-t --no-links`。`-a` 會設定路徑上每一層既有資料夾的擁有者、群組、權限與時間；搬回來時那些是使用者自己的資料夾。實測時 `-a` 因為改不了上層資料夾的群組而報錯。
- **搬回來先收到 `staging.<pid>`**，逐檔確認是一般檔案、SHA-256 與紀錄相同、要放回去的資料夾在路徑所說的位置，才用 `mv -n` 放回去。不直接讓 rsync 寫到 `/`。
- **被停下時只立記號**（`STOP`），手上那個檔案做完才結束，回報寫到 fd 3。刪除清單（`removed.tsv`）在檔案刪成功之後才寫一行；它只是方便 `plans` 計數，哪些檔案還在一律以磁碟上的實際狀態為準。長時間的 rsync 或 SHA-256 執行中收到的停止，要等那個指令結束才生效。
- **`copy`、`remove`、`restore` 是會改動東西的三個子命令。** 加子命令時同時改 `SKILL.md` 的〈這個 skill 的動作〉表；`tests/test_skill.sh` 會比對兩邊。副檔名清單與計畫列的狀態也由測試比對。
- **`awk` 讀兩個檔案時用 `FILENAME == ARGV[1]`**，把路徑交給 `awk` 時用 `ENVIRON`。原因在 `mac-icloud-offload` 的 CLAUDE.md。
- **語言**：`/bin/bash` 3.2，加一支 JXA（`package.js`，判定檔案套件）。只有 `plugin/` 會被安裝。
- 確認與回報的格式照 Foresay，全文寫在 `SKILL.md`。
- 系統輸入都有 `REMOTE_OFFLOAD_*` 覆寫（設定資料夾、SSH 指令、rsync 指令、套件判定）。測試裡的「另一台 Mac」是暫存資料夾，`tests/stubs/ssh` 把指令交給本機的 shell 執行。
- 個人的計畫、搬移紀錄與執行紀錄放 `~/.config/mac-remote-offload/`，`.gitignore` 已擋相關檔名。實測的輸出含家目錄路徑、另一台 Mac 的名稱與卷的名稱，不貼進這個 repo 的任何檔案或 issue。

## 測試

```bash
for t in tests/test_*.sh; do /bin/bash "$t" || break; done
/bin/bash scripts/check-privacy.sh
claude plugin validate plugin
```

實機測試一律用自造的檔案（`head -c N /dev/urandom`），目的地用另一台 Mac 上一個專用的測試資料夾，測完刪掉。
