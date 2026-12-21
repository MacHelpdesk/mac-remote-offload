# mac-remote-offload

把影音檔經 SSH 搬到另一台 Mac 的磁碟，本機留下搬移紀錄：每個檔案原本的路徑、在另一台 Mac 上的路徑與 checksum。之後可以查某個檔案在哪，也可以照紀錄搬回原位。

與 [`mac-icloud-offload`](https://github.com/MacHelpdesk/mac-icloud-offload)、[`mac-disk-space`](https://github.com/MacHelpdesk/mac-disk-space) 同一個系列：先量測，再判讀，最後才動手。

> **狀態：v0.1.1。** 整個流程在 macOS 27.4 對另一台 macOS 27.3 的 Mac 實測過，包括一次 91 個檔案、303 GB 的實跑，細目見〈驗證到哪裡〉。另一台 Mac 中途離線、外接碟被拔掉、由 skill 在 Claude Code 裡從頭跑到尾，都還沒有驗證。

## 它解決什麼

這台 Mac 快滿了，另一台 Mac 接著一顆大的外接碟。把錄影搬過去聽起來是一個動作，其實是三個，而且每一個都有出事的方式：

| 動作 | 會怎麼出事 | 這個工具怎麼做 |
|---|---|---|
| 複製過去 | 傳到一半斷線，那邊留下不完整的檔案，大小看起來差不多 | 兩邊各算一次 SHA-256，相同才寫進搬移紀錄 |
| 刪掉本機那一份 | 還沒確認就刪；或確認之後那邊的檔案壞了 | 只刪搬移紀錄裡的檔案，刪除前重新算一次另一台 Mac 上那一份的 SHA-256 |
| 之後要找回來 | 沒有人記得檔案原本在哪 | 搬移紀錄寫著原始路徑；`where` 查得到，`restore` 搬得回來 |

兩條底線：

- **沒有比對出相同 SHA-256 的檔案，不刪本機那一份。**
- **刪除之前，那個檔案的原始路徑已經寫進本機的搬移紀錄。**

範圍是封閉的：只處理影音檔（副檔名清單寫在腳本裡），另一台機器要是 Mac、用 SSH 金鑰登入。目的地是 iCloud 雲碟時用 `mac-icloud-offload`。

## 三個部分

| 部分 | 位置 | 做什麼 |
|---|---|---|
| skill | `/mac-remote-offload:remote-offload` | 釐清請求 → 產生計畫 → 列出確認格式並等回覆 → 複製並比對 → 刪除本機那一份 → 回報並寫紀錄 |
| 腳本 | `plugin/scripts/remote-offload.sh` | 八個子命令；`copy`、`remove`、`restore` 是會改動東西的三個 |
| 輔助程式 | `plugin/scripts/package.js` | 判定檔案是不是在檔案套件裡（剪輯資料庫、App）。由腳本呼叫 |

## 腳本

```bash
remote-offload.sh plan --host HOST --dest DIR [--min-mb N] SOURCE...   # 列出會搬什麼，寫成一份計畫；只讀
remote-offload.sh show PLAN_ID            # 計畫的每一列：狀態、位元組數、這台的路徑、另一台 Mac 上的路徑
remote-offload.sh plans                   # 每一份計畫：編號、建立時間、另一台 Mac、可搬／已記錄／已刪除的列數
remote-offload.sh copy PLAN_ID DIGEST     # 分批複製過去並比對 SHA-256；相同的寫進搬移紀錄。不刪除
remote-offload.sh status PLAN_ID          # 紀錄裡每個檔案在兩邊的狀態
remote-offload.sh remove PLAN_ID          # 刪除本機那一份；條件見下
remote-offload.sh restore PLAN_ID [PATH...]   # 照紀錄搬回原位（全部，或只有點名的路徑）
remote-offload.sh where TEXT              # 在所有搬移紀錄裡找路徑含 TEXT 的檔案
```

檔案在另一台 Mac 上的位置是「目的地＋這台 Mac 上的完整路徑」：這台的 `<家目錄>/Movies/a.mp4` 會放在 `<目的地><家目錄>/Movies/a.mp4`。兩個檔案不會撞名，從那一邊也看得出原本在哪。

`plan` 輸出的範例（數字是虛構的）：

```
plan_id=20260101-120000-123
plan_digest=0123456789ab
host=other-mac
dest=/Volumes/Archive/backup
rows_ready=40
rows_conflict=0
rows_in_cloud_folder=0
rows_in_package=2
rows_resource_fork=0
rows_unsafe_name=0
bytes_ready=120000000000
below_min=15
scan_errors=0
free_kb_here=9000000
free_kb_there=1400000000
space_enough=yes
```

計畫裡每一列有一個狀態，清單是封閉的。只有 `ready` 的列會被複製：

| 狀態 | 意思 |
|---|---|
| `ready` | 可以搬 |
| `conflict` | 另一台 Mac 的同一個位置已經有東西。不覆寫，也不比對內容 |
| `in-cloud-folder` | 來源在 iCloud 雲碟或別的雲端同步資料夾裡 |
| `in-package` | 來源在檔案套件裡，搬出去會弄壞它 |
| `resource-fork` | 檔案帶資源分支；它不會被複製過去，checksum 也不涵蓋它 |
| `unsafe-name` | 路徑含 tab、換行、CR 或反斜線 |

`remove` 對搬移紀錄裡的每個檔案，三件事都成立才刪；任何一件不成立就留著並回報：

1. 它是搬移紀錄裡的一行，也就是複製之後兩邊的 SHA-256 相同。
2. 這台的檔案從算 SHA-256 之後沒有變（大小、修改時間、inode）。
3. 另一台 Mac 剛剛回答：那一份還在，大小相同，當場重新算出的 SHA-256 也與紀錄相同。一個檔案算完就刪那一個。

另一台 Mac 沒有回答時（沒開機、磁碟沒接著），一個檔案都不會刪。目的地原本在外接碟上、現在同一個路徑卻落在那台 Mac 的內建磁碟上時也一樣。

結束碼：`0` 成功；`2` 有檔案失敗；`3` 沒有找到（`plan` 沒有影音檔，`where` 沒有符合的）；`64` 被拒絕，原因在錯誤訊息裡；被停下時 `143` 或 `130`，手上那個檔案做完才結束。

## 刪了之後空間沒有回來

這台有時光機本機快照時，刪掉的檔案還被快照留著，空間算在「可清除」裡，`df` 與多數程式看不到。實跑時刪除 303 GB 之後，可用空間只多了約 12 GB，可清除多了約 260 GB。快照過期（通常 24 小時內）或系統需要空間時會回收；要現在就拿回來得刪除本機快照，見 [`mac-disk-space`](https://github.com/MacHelpdesk/mac-disk-space)。刪了快照之後，剛搬走的檔案在這台就完全沒有了。

## 確認與回報

skill 對會改動東西的動作照 Foresay（人機確認協定）：先算出會做什麼而不執行；內容會離開這台 Mac（`copy`）或做了收不回（`remove`）的動作，先列出固定格式給使用者確認，做完用另一個固定格式回報實際發生的事。兩個格式的全文在 `plugin/skills/remote-offload/SKILL.md`。

- `copy` 的確認綁在計畫編號加摘要值上，計畫檔和確認時不同就拒絕。
- `--host` 與 `--dest` 只接受一小組字元（字母、數字與少數符號），因為這兩個值會進到另一台 Mac 上執行的指令裡；檔名一律從標準輸入傳，不進指令列。

## 個人的設定與紀錄

這個 repo 只放方法與工具。你的計畫與紀錄放在 `~/.config/mac-remote-offload/`：

| 檔案 | 內容 |
|---|---|
| `plans/<編號>.tsv` | 一份計畫 |
| `plans/<編號>.record.tsv` | **搬移紀錄**：SHA-256、位元組數、算 SHA-256 時的修改時間與 inode、這台的路徑、另一台 Mac 上的路徑。一行一個檔案 |
| `plans/<編號>.removed.tsv` | 哪些檔案的本機那一份已經刪除、什麼時候刪的 |
| `records/` | 每次執行的輸出與 skill 寫的紀錄 |

**搬移紀錄不要刪。** 它是搬走的檔案唯一寫著原始路徑的地方。建議把 `~/.config/mac-remote-offload/` 納入你的備份；它很小。

## 安裝

```
/plugin marketplace add MacHelpdesk/mac-helpdesk
/plugin install mac-remote-offload@mac-helpdesk
```

## 測試

```bash
for t in tests/test_*.sh; do /bin/bash "$t" || break; done
/bin/bash scripts/check-privacy.sh
```

測試不連任何機器：`HOME` 指到暫存資料夾，「另一台 Mac」是另一個暫存資料夾，`tests/stubs/ssh` 把指令交給本機的 shell 執行。系統輸入都有 `REMOTE_OFFLOAD_*` 的覆寫。

## 驗證到哪裡

已實測（macOS 27.4 對 macOS 27.3，Thunderbolt 直連，2026-12-21）：

- 整個流程兩次，每次兩到三個自造檔（23 到 34 MB），檔名含空白、中文、以 `-` 開頭：規劃、複製、比對、刪除、查詢、搬回，搬回來後內容相同。
- 把另一台 Mac 上那一份改掉一個位元組（大小不變）之後，`remove` 沒有刪本機那一份。
- 這台的 rsync 3.4.4 對另一台 Mac 內建的 openrsync，兩個方向都能傳。兩邊都是內建的 openrsync 時只有測試驗過（CI 的機器沒有別的 rsync），沒有對真的另一台 Mac 跑過。
- 新建的目的地資料夾模式是 `700`。
- 一次實跑：91 個檔案、303.4 GB（最大的 15 GB），全部進了搬移紀錄並刪除本機那一份。過程中連線斷了十幾次：單一連線的版本重試五次後只傳完 18 個，改成每批約 8 GB、每批一條新連線之後傳完其餘 73 個。連線為什麼會斷沒有查出來。

未驗證：

- 另一台 Mac 中途離線、磁碟寫滿、外接碟被拔掉之後的拒絕。
- 另一台 Mac 的登入 shell 不是 zsh 或 bash。
- 經區域網路或 VPN，不是直連。
- 由 skill 在 Claude Code 裡從頭跑到尾。
- 其他 macOS 版本。

已知限制（細節在 `SKILL.md`）：延伸屬性不會複製過去；兩台 Mac 掛著同一個網路磁碟時腳本分不出兩邊讀到的是同一份；這台的檔案有沒有變看的是大小、修改時間與 inode，刪除前不重算這台的 SHA-256。

## 授權

MIT，見 `LICENSE`。
