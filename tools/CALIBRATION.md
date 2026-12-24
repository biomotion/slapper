# 拍打偵測校正

偵測門檻（`DetectorConfig` 的 5 個靈敏度 preset）目前沿用 MacSlapApp 在 M5 MacBook Pro 上量到的數字。MacBook Air 比較輕、沒有風扇，同樣力道拍下去量到的 g 值會不一樣，所以要用**你這台電腦**錄的資料來校正。

App 有兩種偵測引擎（設定 › 拍打 › 進階 › 偵測方式）：

- **jerk**（預設，介面上叫「標準（建議）」）：看「扣掉重力後的加速度」和「變化速度（jerk）」。門檻沿用 MacBook Pro 上量到的數字，**還沒有校正過**。
- **vote**（選用，介面上叫「投票式（實驗性）」）：SlapMac 的「5 種演算法投票」，照開源的 spank／detector.go 移植（高通濾波後，STA/LTA、CUSUM、kurtosis、peak/MAD 四種偵測器投票）。

要不要把預設改成 vote，要用你錄的資料比較兩種引擎後再決定（見「比較兩種偵測引擎」）。

整個流程分兩步：

1. `tools/calibrate.sh`：帶你一項一項錄下各種動作（靜止、打字、拍打、敲桌……）。
2. `slapper-replay`：把錄好的資料丟進 App 實際使用的偵測器，看每個靈敏度（和每種引擎）會抓到幾下、誤判幾下。

---

## 準備

- 人要在電腦前，預留約 15 分鐘（實際錄製約 6 分鐘）。
- Mac 放在堅硬的桌面上，螢幕以平常的角度打開。記下目前是接電源還是用電池。
- 先打開「文字編輯」（或任何編輯器），打字類的項目要在那裡打，**不要在終端機視窗裡打字**。
- 從選單列結束 Slapper App。感測器是全系統共用的，兩邊同時用會互相干擾。
- 關掉會發出聲音的 App，喇叭音量調低。

## 執行

```bash
cd <專案資料夾>
tools/calibrate.sh --dry-run                      # 先走一遍流程，不會錄製，也不會碰到感測器
tools/calibrate.sh                                # 實際錄製全部 12 項
tools/calibrate.sh --only rest,lid_slap_hard      # 只錄（或補錄）某幾項
tools/calibrate.sh --list                         # 列出所有項目
```

- 第一次執行時，如果還沒編譯過 `probe-kit/accel` 的 slap-recorder，腳本會先自動編譯（約 1 分鐘）。
- 每一項會先說明要做什麼，按 Enter 才開始錄。輸入 `s` 跳過這一項，`q` 結束錄製。
- 錄製中終端機會即時顯示峰值（`lin` 是扣掉重力後的加速度，`jerk` 是變化速度）。**開始後先等 1–2 秒再動作**，每下之間間隔約 2 秒。
- 錄完一項後：Enter 繼續下一項；`r` 重錄（上一份會移到 `discarded/`，不會被回放）；`q` 結束。
- 錄製中按 Ctrl-C 只會提前結束這一項，然後回到提示；在提示畫面按 Ctrl-C 則會結束整個流程。
- 實際錄製一定要在終端機裡互動執行；不是在終端機裡執行時（例如被其他程式呼叫），腳本會拒絕開始。
- 錄製檔存在 `recordings/<時間戳記>/<項目>_<時間>.csv`。全部錄完會自動執行回放，結果同時存成 `recordings/<時間戳記>/replay.txt`。

### 錄製項目

| 項目 | 秒數 | 要做的事 | 預期（expect） |
|---|---|---|---|
| `rest` | 20 | 不要碰 Mac，也不要碰桌子 | 0 |
| `typing_normal` | 30 | 在編輯器裡正常打一段文字 | 0 |
| `typing_hard` | 20 | 用力快速打字，猛敲空白鍵和 Return | 0 |
| `trackpad_click` | 20 | 觸控板正常按 10 下，再深按（Force Touch）10 下 | 0 |
| `palm_tap` | 30 | 手掌在掌托上輕拍 10 下 | 10 |
| `lid_slap_light` | 30 | 螢幕背面輕拍 10 下 | 10 |
| `lid_slap_hard` | 30 | 螢幕背面用力拍 10 下（不要大力到傷到螢幕） | 10 |
| `side_slap` | 30 | 機身左側或右側邊緣拍 10 下 | 10 |
| `table_knock` | 30 | 在離 Mac 約 10 公分、再到約 40 公分處的桌面各敲 10 下 | 0 |
| `lid_open_close` | 40 | 慢慢闔到約 20° 再打開 5 次，再快速半闔 3 次（不要完全闔上） | 0 |
| `carry` | 30 | 拿起 Mac 走幾步再放下，重複一次 | 0 |
| `mixed` | 60 | 打字中隨機拍 5 下，記下大約第幾秒拍的 | 5 |

「預期」是回放表格裡 `expect` 欄的值：應該完全不觸發的項目是 0，拍打類是 10。

## 感測器安全

- slap-recorder 在正常結束、Ctrl-C、被終止（SIGTERM）以及自己的逾時保護時，都會把加速度計關回去（或還原成錄製前其他 App 設定的速率）。
- `calibrate.sh` 結束時（只要這次有開始錄製）會再執行一次 `slap-recorder --sleep-now` 確保感測器關閉。如果開始前已經有其他 App 在使用感測器，就不會執行這一步，以免把那個 App 的感測器關掉。
- 想自己確認時：

  ```bash
  probe-kit/accel/slap-recorder/slap-recorder --status      # 應該顯示 accel streaming: 0 events/s
  probe-kit/accel/slap-recorder/slap-recorder --sleep-now   # 如果不是 0，用這行關掉
  ```

- `lid_open_close` 時如果不小心把螢幕完全闔上，Mac 可能會睡眠；錄製程式遇到系統睡眠的行為還沒測試過。這一項錄完後腳本會自動檢查感測器狀態，必要時執行 `--sleep-now`。

## 隱私

原始加速度資料可能洩漏你打了什麼字（有論文可以從加速度計推測按鍵）。錄製檔只留在本機，不要上傳或分享。`recordings/` 已列在 `.gitignore` 中。校正完不需要時可以刪除：`rm -r recordings/<時間戳記>`。

---

## 看懂回放結果

之後隨時可以重新回放：

```bash
swift run -c release slapper-replay recordings/<時間戳記>/*.csv                     # 完整報告（jerk 引擎、5 個 preset）
swift run -c release slapper-replay --quiet recordings/<時間戳記>/*.csv             # 只看總表
swift run -c release slapper-replay --cooldown 0.5 recordings/<時間戳記>/*.csv      # 冷卻時間改成和 App 設定相同
swift run -c release slapper-replay --preset high recordings/<時間戳記>/*.csv       # 只看某個靈敏度
swift run -c release slapper-replay --slider 0.3 recordings/<時間戳記>/*.csv        # 用滑桿位置（0…1，和 App 的滑桿相同）
swift run -c release slapper-replay --engine vote recordings/<時間戳記>/*.csv       # 改用投票引擎
swift run -c release slapper-replay --engine both --quiet recordings/<時間戳記>/*.csv  # 兩種引擎對照
swift run -c release slapper-replay --json recordings/<時間戳記>/*.csv > r.json     # 機器可讀格式
```

- `--preset` 和 `--slider` 都可以重複指定；兩個都沒指定時，跑全部 5 個 preset。
- 滑桿位置和 App 的「觸發力道」滑桿完全相同：0 最靈敏（輕輕碰就響）、1 最鈍（用力拍才響）。5 個 preset 剛好落在 0、0.25、0.5、0.75、1，中間的位置用幾何內插。
- 報告最上面的 `columns:` 會列出每一欄用的門檻，例如 `vote:high  vote slider 0.25: min amplitude 0.053 g`。

### 每個檔案的段落

```
== recordings/20261012-201500/lid_slap_hard_20261012-201812.csv
   24000 samples, 30.00 s, 800.0 Hz, seq gaps 0, max dt 1.3 ms, hid_idle known 100 %, class lid_slap_hard (expect 10 hits)
   [high] 10 events: 10 accepted, 0 rejected
        t (s)   peak g   jerk g/s  tier    int  hid ms  gate
        2.012    0.812        640  slap   0.36    8000  accept
```

- 第一行是資料品質：取樣率應該約 800 Hz，`seq gaps`（漏掉的報文數）應該是 0，`max dt`（最大取樣間隔）在幾 ms 內都正常。jerk 引擎的門檻是以 800 Hz 為準，取樣率差很多時會另外提示；vote 引擎的視窗用秒定義，任何取樣率都適用。
- 每個靈敏度（`[veryHigh]`、`[high]`……；用 `--slider` 時是 `[s0.30]`）列出偵測到的每一下：
  - `t (s)`：從檔案開頭算起的觸發時間。`mixed` 可以拿來對照你記下的拍打時間。
  - `peak g`：扣掉重力後的峰值加速度（單位 g）。
  - `jerk g/s`：峰值的變化速度。拍打很「尖」，jerk 通常是數百 g/s；打字和搬動比較緩。
  - `tier`：`tap`（< 0.5 g）、`slap`（< 1.5 g）、`punch`（≥ 1.5 g），App 會依此選不同音效。vote 引擎的 `punch` 另外要求 4 種偵測器都投票。
  - `int`：力道 0–1，決定音量。
  - `hid ms`：這一下和最近一次鍵盤／觸控板輸入相差幾毫秒（負數表示輸入發生在這一下之後）。
  - `votes`（只有 vote 引擎）：哪幾種偵測器投了票，`S` = STA/LTA、`C` = CUSUM、`K` = kurtosis、`M` = peak/MAD，`-` 表示沒投。
  - `gate`：`accept` 會出聲；`reject: typing` 是「80 ms 內有打字而且峰值低於 0.5 g」，判定為打字造成的震動；`reject: cooldown` 是距離上一次出聲還不到冷卻時間（同一下拍打的餘震常會這樣被擋掉）。
- 回放的判斷順序和 App 完全相同：偵測器 → 打字判斷 → 冷卻時間。冷卻時間預設 1.0 秒（App v2 的預設值）；如果你在 App 裡改過，用 `--cooldown 秒數` 設成一樣，`--cooldown 0` 則是不套用冷卻時間。

### 總表

以下數字僅為示意：

```
summary: accepted/rejected events per file and detector (accepted = the app would play: gate, then cooldown 1.00 s; expect = hits the class should give)
file                          expect  veryHigh  high      medium    low       veryLow
rest_20261012-201500               0  0/0       0/0       0/0       0/0       0/0
typing_hard_20261012-201600        0  3/41      0/12      0/0       0/0       0/0
lid_slap_hard_20261012-201812     10  10/0      10/0      10/0      8/0       4/0
...
------------------------------------------------------------------------------------
false positives (expect 0)            5         1         0         0         0
hits (expect > 0)                     48/50     45/50     38/50     30/50     12/50
extra triggers (expect > 0)           3         1         0         0         0
```

- 每一格是「會出聲的次數／被擋掉的次數」（擋掉的原因包含打字和冷卻時間）。
- `expect` 是這個項目應該出聲的次數；`?` 表示檔名不是標準項目名稱。
- `false positives`：所有 `expect 0` 的檔案裡，總共誤出聲幾次。**越少越好，目標是 0。**
- `hits`：拍打類檔案裡抓到幾下／應該抓到的總數。重複觸發不算，每個檔案最多算到 expect。**越多越好。**
- `extra triggers`：拍打類檔案裡多出來的出聲次數，包括「重複觸發」（和上一次出聲相隔不到 1 秒，錄製時每下約隔 2 秒，所以多半是同一下被算了兩次）和超過 expect 的部分。**越少越好。** 這一行和 `hits` 分開計算，所以多出來的次數不會抵銷漏掉的拍打。

### 比較兩種偵測引擎（`--engine both`）

```bash
swift run -c release slapper-replay --engine both --preset high --slider 0.4 recordings/<時間戳記>/*.csv
```

- 每個設定都會用兩種引擎各跑一次，欄位名稱變成 `jerk:high`、`vote:high`、`jerk:s0.40`、`vote:s0.40`。總表和上面一樣，一次看完兩種引擎的誤判與抓到的次數。
- 每個檔案多一行對照（以下為示意）：

  ```
  [compare high] triggers jerk 10 / vote 11: 10 same hit (≤ 50 ms, mean Δt 0.4 ms), 0 jerk only, 1 vote only; accepted jerk 10 / vote 11
       vote only at 5.510 s, peak 0.304 g
  ```

  這裡比的是**偵測器的觸發**（還沒經過打字判斷和冷卻時間）：兩種引擎的觸發時間相差 ≤ 50 ms 算是同一下；`jerk only`／`vote only` 是只有其中一種引擎抓到的，下面會列出時間和峰值，方便回頭看是哪一下。
- 最後多一張 `engine comparison` 表，每格是「同一下／只有 jerk／只有 vote」。

怎麼解讀：

- 在 `expect 0` 的檔案（靜止、打字、敲桌、開合螢幕、搬動）裡，`vote only` 就是投票引擎多出來的誤判。
- 在拍打類檔案裡，`vote only` 多半是 jerk 引擎沒抓到的輕拍（投票引擎在預設靈敏度的門檻比較低：0.053 g 對 0.25 g）。
- 想讓 vote 成為預設，至少要 `false positives` 和 jerk 一樣是 0，`hits` 不比 jerk 少。歡迎開 issue 附上機型和 `--engine both --quiet` 的總表（只附總表，不要附錄製檔）。

### 怎麼挑靈敏度

1. 先看 `false positives`，找出是 0（或接近 0）的靈敏度。
2. 在這些靈敏度裡，挑 `hits` 最高、`extra triggers` 也低的那個。
3. 如果誤判集中在某一類，看那一類的事件清單找原因：
   - 打字、觸控板：`gate` 應該是 `reject: typing`。如果是 `accept`，看 `hid ms` 是否大於 80，或 `peak g` 是否超過 0.5 g。
   - 敲桌：通常 jerk 比拍打低，可以試著提高 jerk 門檻（見下一節）。
   - 搬動、開合螢幕：App 會另外用蓋子角度略過開闔中的震動，回放沒有這一步，所以 `lid_open_close` 的誤判會比實際多。搬動電腦目前沒有排除機制，屬於已知限制。vote 引擎沒有 jerk 判斷，快速傾斜或拿起電腦時比 jerk 引擎容易觸發一次。
4. 輕拍（`palm_tap`、`lid_slap_light`）在較不敏感的設定下抓不到是正常的，代表輕拍不會出聲。
5. 兩種引擎的 g 值都是「扣掉重力後的峰值」，但門檻範圍不同：jerk 引擎 0.15–1.10 g，vote 引擎 0.02–1.0 g（滑桿 0 → 1，幾何內插）。SlapMac 網頁示範的 0.001–0.100 g 是它自己的刻度，數字不能直接比。

### 試自訂門檻

`--custom 振幅g,jerk,重擊g` 會多一欄 `custom`（只適用 jerk 引擎），可以反覆調整：

```bash
swift run -c release slapper-replay --quiet --custom 0.3,25,0.8 recordings/<時間戳記>/*.csv
```

- 第 1 個數字（振幅門檻，g）：扣掉重力後要超過多少，**而且** jerk 也要超過第 2 個數字才算一下。
- 第 2 個數字（jerk 門檻，g/s）：用來排除緩慢的晃動。
- 第 3 個數字（重擊門檻，g）：超過這個值時只看振幅、不看 jerk 就直接算一下。

vote 引擎只有一個門檻（最小振幅），用 `--engine vote --slider 位置` 試不同的值就好。

找到理想的數字後，可以改 `Sources/SlapCore/Contracts.swift` 的 `DetectorConfig.preset`，或開 issue 附上機型、數字和總表（不要附錄製檔）。

### 原始統計

想直接看各類動作的峰值分佈（例如打字最大到多少 g、輕拍最小是多少 g），可以用 probe-kit 的統計腳本：

```bash
python3 probe-kit/accel/slap-recorder/summarize.py recordings/<時間戳記>/*.csv
```

打字、觸控板、敲桌的最大值和拍打類的最小值之間的空隙，就是門檻應該落在的範圍。

---

## jerk 引擎怎麼判斷（簡述）

1. 用時間常數 0.5 秒的移動平均估計重力並扣掉，得到線性加速度 `m`。撞擊期間重力估計會凍結，避免被撞擊拉偏。
2. 計算 jerk：線性加速度三個軸的變化量總和除以取樣間隔（取樣時間用核心時間戳記，不受批次送達影響）。
3. 門檻會隨背景噪音自動調高（噪音底 + 7 倍離散度），但不會低於 preset 的振幅門檻。
4. 觸發條件：（`m` ≥ 門檻 **且** jerk ≥ jerk 門檻）**或** `m` ≥ 重擊門檻。啟動後 0.3 秒內不觸發。
5. 觸發後 50 ms 內取峰值，之後 140 ms 內不再觸發（避免機身餘震重複計算）。
6. 持續超過 0.25 秒的大振幅視為傾斜或搬動，不算拍打，重力估計也會恢復追蹤。同一段連續超過門檻的振動最多只觸發一次（例如快速傾斜），要先降回門檻以下才能再觸發。
7. 通過打字判斷後，再套用冷卻時間（App 設定，預設 1.0 秒），才會出聲。

## vote 引擎怎麼判斷（簡述）

照 spank／detector.go 的做法，但所有視窗都用秒定義（detector.go 用 100 Hz 的樣本數），所以 100、400、800 Hz 都適用：

1. 高通濾波去掉重力（detector.go 的 α 0.95，約 0.19 秒的時間常數），得到 `m`。
2. 四種偵測器各自判斷「現在有沒有異常」：
   - **STA/LTA**（3 個時間尺度：0.03／0.15／0.5 秒對 1／5／20 秒）：短期能量突然比長期能量高很多。只有「剛開始」的那一刻算一票（30 ms 內有效）。
   - **CUSUM**：`m` 突然偏離長期平均。持續偏離超過 0.1 秒（穩定的震動、慢慢傾斜）就不再投票。
   - **kurtosis**（最近 1 秒）：分佈裡有尖銳的突出值。
   - **peak/MAD**（最近 2 秒）：這個值離中位數超過 2 個穩健標準差。
3. 觸發條件：`m` ≥ 最小振幅（靈敏度滑桿的 g 值）**且** 至少 2 種偵測器投票。啟動後 0.5 秒內不觸發（用這段時間建立背景基準）。
4. 峰值保持 50 ms、之後 140 ms 不再觸發、持續超過 0.25 秒的大振幅不算、同一段振動最多觸發一次，都和 jerk 引擎相同。
5. 投票能擋掉的：持續的震動（例如喇叭很大聲、車上），開始時最多觸發一兩次，之後就安靜；慢慢傾斜或調整螢幕角度。擋不掉的：比門檻大的打字（最靈敏的位置才會發生，交給打字判斷）、快速傾斜或拿起電腦（開始的瞬間會觸發一次）。
