# Slapper 開發說明

這份文件給開發、測試和除錯用。一般的安裝、更新、移除和使用方式在 [README.md](../README.md)；每個開關的位置和預設值在 [FEATURES.md](FEATURES.md)；設計細節在 [ARCHITECTURE.md](ARCHITECTURE.md)。

> **`make run` 只給開發測試用，跑的是 `dist/Slapper.app` 那一份。** 平常使用的是 `make setup` 裝到 `~/Applications/Slapper.app` 的那一份。兩份的 bundle ID 相同，同時存在容易搞混（例如登入項目、權限指到哪一份），所以 `make setup` 安裝時會刪掉 `dist/Slapper.app`；`make run` 也會拒絕在任何一份執行中時再啟動一份。

## 需求

- 有 SPU 加速度計的 Apple Silicon MacBook。目前只在 MacBook Air M5（Mac17,3）、macOS 27 上開發和檢查過。
- macOS 14.6 以上。
- 只需要 **Command Line Tools**（Swift 6.x），不需要 Xcode。
- 專案要放在**路徑沒有空白**的資料夾，否則 Makefile 會出錯。
- 不需要 root。只有在你打開對應功能時才會詢問權限：入侵者自拍（相機）、畫面效果與簡約外觀（螢幕錄製）、闔蓋不睡（管理員密碼）、解除警戒（Touch ID／密碼）。

## make 目標

| 指令 | 給誰 | 做什麼 |
|---|---|---|
| `make setup` | 所有人 | 安裝或更新：編譯到 `.build/stage`、結束正在執行的兩份 Slapper（dist 和 ~/Applications，5 秒內沒結束就停下來）、放到 `~/Applications/Slapper.app` 並重新簽章、刪掉 `dist/Slapper.app`、打開它 |
| `make uninstall` | 所有人 | 結束 Slapper，刪掉 `~/Applications/Slapper.app` 和 `dist/Slapper.app`；設定、記錄檔和入侵者照片保留。最後唯讀檢查 `pmset -g`，闔蓋不睡沒還原時會提醒 |
| `make purge` | 所有人 | uninstall 再加上 `defaults delete com.biomotion.slapper`、刪掉 `~/Library/Application Support/Slapper` 和 `~/Library/Logs/Slapper`。`restore-journal.json` 還在（有沒還原的音量或桌布）時拒絕執行，除非 `FORCE=1`。`~/Pictures/Slapper` 和 iCloud 雲碟的資料夾不刪；`tccutil` 的指令只印出來，不執行 |
| `make dmg` | 所有人 | 編譯並用 `hdiutil` 做成拖曳安裝的 `dist/Slapper-<VERSION>-<BUILD_NUMBER>.dmg`（給別台 Mac 用），裡面有 Slapper.app、「應用程式」捷徑和 `tools/dmg-readme.txt` 的安裝說明 |
| `make package` | 所有人 | 同樣內容打包成 `dist/Slapper-<VERSION>-<BUILD_NUMBER>.zip` |
| `make build` | 開發 | `swift build -c release --product Slapper` |
| `make app` | 開發 | build ＋ 組裝 `$(DIST)/Slapper.app` ＋ 驗證每個音效包 ＋ vtool ＋ codesign（固定 DR）＋ verify；最後印出「完成：<bundle 路徑>」 |
| `make icon` | 開發 | 用 `tools/make-icon.swift` 離屏畫出圖示，`iconutil` 轉成 `Resources/AppIcon.icns`（只有改圖示時才需要） |
| `make test` | 開發 | `swift test $(TEST_ARGS)`（Swift Testing）。例：`make test TEST_ARGS="--filter UX"` |
| `make validate-packs` | 開發 | 用 App 自己的驗證器檢查 `Resources/Packs` |
| `make run`／`make run-muted` | 開發 | 用 `open` 啟動 `dist/Slapper.app`（run-muted 加 `SLAPPER_MUTE=1`）；任何一份在執行中就拒絕（`NEW_INSTANCE=1` 例外） |
| `make stop` | 開發 | 結束 App（只比對 App 執行檔的完整路徑，不會動到守護行程） |
| `make install` | 開發 | 把 `dist/Slapper.app` 複製到 `~/Applications` 並重新簽章；兩份都不在執行時才能跑 |
| `make calibrate`／`make replay`／`make hwcheck` | 開發 | 校正錄製、回放偵測器、感測器診斷與緊急關閉 |
| `make clean` | 開發 | 刪除 `.build` 與 `dist` |

## 打包流程

`make app`（`make setup` 和 `make package` 也是用它）只用 Command Line Tools：

1. `swift build -c release` 產生 arm64 的 `Slapper` 執行檔。
2. 用 `vtool -set-build-version macos 14.6 <SDK 版本> -replace` 把 `LC_BUILD_VERSION` 的 sdk 改成實際的 SDK 版本（SwiftPM 會把它標成部署目標 14.6，AppKit／SwiftUI 會因此走相容模式）。
3. 組裝 `Slapper.app`：`Contents/MacOS/Slapper`、`Info.plist`（`CFBundleShortVersionString` = VERSION、`CFBundleVersion` = BUILD_NUMBER、`LSMinimumSystemVersion` = 14.6、`LSUIElement` 只在選單列顯示、`CFBundleIconFile` = AppIcon）、`PkgInfo`、`Resources/AppIcon.icns`，以及 `Resources/Packs` 的 14 個內建音效包。
4. 用 App 自己的驗證器（`Slapper --slapper-validate-packs <資料夾>`）把每個音效包都解碼檢查一次；任何一個不通過，`make app` 就失敗。
5. `codesign --force --sign - --timestamp=none --requirements '=designated => identifier "com.biomotion.slapper"'`：ad-hoc 簽章，designated requirement 固定成 bundle ID，所以重新編譯後，登入項目、相機和螢幕錄製的權限都還有效。
6. `codesign --verify --strict`，並檢查 DR 和 vtool 的 sdk。
7. `make setup` 再用 `ditto` 放到 `~/Applications/Slapper.app` 並重新簽章。

同一個執行檔另外還有三種模式：感測器安全守護（`--slapper-sentinel`）、闔蓋不睡的 root 守護（`--slapper-keepawake-guard`）、音效包驗證器（`--slapper-validate-packs`）。沒有公證，也沒有自動更新；`make dmg`／`make package` 的產物搬到別台 Mac 時，第一次打開要在「系統設定 › 隱私權與安全性」按「仍要打開」。

## 編譯、執行與變數

- `HERMETIC` 預設是 1：SwiftPM 的快取、設定與暫存檔都留在 `.build/` 裡，不寫到 `~/.swiftpm` 或 `~/Library`。要用 SwiftPM 的共用資料夾就加 `HERMETIC=0`。
- 一律用 `open`（也就是 `make run`）啟動 .app，不要直接執行裡面的執行檔。
- App 已經在執行時，`make run` 和 `make run-muted` 會拒絕再啟動一份（請先 `make stop`），否則新的環境變數（例如靜音）不會生效。自動化檢查另一份 bundle 時可以用 `DIST=… NEW_INSTANCE=1`（見下方「無聲的自動化檢查」）。
- `make app` 會用 App 本身的驗證器（`Slapper --slapper-validate-packs <資料夾>`）檢查打包進去的每個音效包：manifest、v2 規則、每個音檔都存在而且解碼得出聲音。任何一個不通過，`make app` 就失敗。
- 簽章固定了 designated requirement（`identifier "com.biomotion.slapper"`），所以重新編譯後，登入項目設定仍然有效。
- 「登入時自動打開」只能在 `/Applications` 或 `~/Applications` 裡的那一份打開（`make setup` 裝的就是）。只有在設定視窗切換開關時，App 才會呼叫 `SMAppService` 註冊或取消。如果狀態顯示「等待允許」，按下按鈕就會打開「系統設定 › 一般 › 登入項目」。

常用的 make 變數：

| 變數 | 用途 |
|---|---|
| `VERSION`、`BUILD_NUMBER` | 寫入 Info.plist 的版本號（預設 0.2.0／編譯當下的時間，例如 202610191312，「關於」看得到） |
| `HERMETIC` | 預設 1（SwiftPM 的資料都放在 `.build/`）；`HERMETIC=0` 關掉 |
| `TEST_ARGS` | 傳給 `swift test` 的參數，例如 `make test TEST_ARGS="--filter UX"` |
| `FORCE=1` | `make purge`：還原紀錄裡還有東西時也照樣刪除 |
| `DIST` | 組裝的資料夾（預設 `dist`；例如 `DIST=.build/check-dist` 另外組一份檢查用的 bundle） |
| `INSTALL_DIR` | `make setup`／`make install` 的目的地（預設 `~/Applications`） |
| `LOG_DIR`、`AUTOQUIT` | `make run`／`run-muted`：記錄檔資料夾、N 秒後自動結束 |
| `SUITE`、`SUPPORT_DIR`、`NO_SENSORS=1`、`SKIP_ONBOARDING=1`、`SAFE=1`、`EVENTS`、`ACTIONS`、`PACKS_DIR`、`FLASH_DRY_RUN=1` | `make run`／`run-muted` 時傳給 App 的環境變數（對照下表） |
| `SYSTEM_DRY_RUN=1`、`MOTIONCUES_DRY_RUN=1`、`LIDFX_DRY_RUN=1`、`SELFIE_DRY_RUN=1`、`INTRUDER_DIR`、`ICLOUD_DIR`、`RESTORE_JOURNAL` | 檢查防盜、暈車輔助、畫面效果用的變數（對照下表） |
| `NEW_INSTANCE=1` | 用 `open -n` 另外啟動一份（即使已經有 Slapper 在執行）；通常搭配 `NO_SENSORS=1` |

App 讀取的環境變數：

| 環境變數 | 用途 |
|---|---|
| `SLAPPER_MUTE=1` | 本次執行強制靜音：引擎輸出位元級的靜音，規劃好的音效只寫記錄、不播放（不寫入設定） |
| `SLAPPER_NO_SENSORS=1` | 不建立加速度計服務、不喚醒感測器、不啟動守護行程，也不開啟蓋子角度感測器、USB 與電源監聽，不監聽螢幕鎖定（完全不碰 IOKit，也不讀真正的鎖定狀態）；注入的事件照常走同一條路徑處理 |
| `SLAPPER_DEFAULTS_SUITE` | 設定與拍打次數改存在這個 UserDefaults suite，絕不碰真正的設定；名稱不能用時改用記憶體。這種執行結束時，也會把 AppKit／SwiftUI 這次在 App 本身 defaults 寫入的視窗位置、分頁等 key 復原（新增的移除、改過的改回原值）；只復原這個行程自己寫的，而且之後沒被別的行程（例如你自己正在用的 Slapper）改過的 key |
| `SLAPPER_SUPPORT_DIR` | 取代 `~/Library/Application Support`：匯入的音效包、感測器擁有者記錄都放到 `<資料夾>/Slapper/` |
| `SLAPPER_SKIP_ONBOARDING=1` | 啟動時不打開歡迎流程（不寫入設定） |
| `SLAPPER_FLASH_DRY_RUN=1` | 螢幕閃光照常計算不透明度與限流並寫記錄，但不開任何視窗 |
| `SLAPPER_DEBUG_EVENTS` | 注入事件（秒數從啟動算起），走和硬體相同的路徑，見下方「注入事件的文法」 |
| `SLAPPER_DEBUG_ACTIONS` | 模擬介面操作，例如 `import=/路徑@2,select=custom-x@5,preview@6,slapTest.start@1,slapTest.stop@3,resetAll@4,resetAll=counter@5,resetCount@6,finishOnboarding=both@7,showOnboarding@8,rescan@9,settings=packs@10`（`settings[=general\|slap\|packs\|usb\|lid\|power\|antiTheft\|motionCues\|lidEffects\|about]` 打開設定視窗；路徑不能含「,」或「@」）。USB 與音效欄位另有 `usb.learn`（學習下一個裝置）、`usb.learn.cancel`、`usb.learn.save`（把學到的草稿存成規則）、`previewSlot=<usb.attach\|usb.detach\|lid.open\|lid.close\|lid.creak\|power.connect\|power.disconnect>`（和該欄位的 ▶ 試聽相同）。防盜與畫面另有 `antiTheft.arm`、`antiTheft.disarm`、`keepAwake.on`、`keepAwake.off`、`keepAwake.repair`、`testSiren`、`testSelfie`（測試拍照；SAFE_MODE 不會開相機，`SLAPPER_SELFIE_DRY_RUN=1` 時存一張產生的照片）、`motionCues.recenter`、`motionCues.reset`、`lidEffects.preview`、`setting=<開關>:<on\|off>`（`slap.enabled`、`usb.enabled`、`usb.followSlapPack`、`antiTheft.enabled`、`antiTheft.usbTriggers`、`motionCues.enabled`、`motionCues.runInLowPowerMode`、`lidEffects.enabled`、`lidEffects.runInLowPowerMode`、`lid.creakEnabled`、`lid.openCloseEnabled`、`power.enabled`、`usb.playOnAttach`、`usb.playOnDetach`、`antiTheft.playArmCues`、`antiTheft.motionTriggers`） |
| `SLAPPER_DEBUG_TOGGLE_AT` | 例如 `3,9`：在第 3、9 秒切換「拍打模式」（和選單上的開關走同一條路徑，會寫入設定） |
| `SLAPPER_PACKS_DIR` | 開發用：額外的音效包資料夾（優先於內建包） |
| `SLAPPER_LOG_DIR`、`SLAPPER_LOG_STDERR=1`、`SLAPPER_AUTOQUIT_SECONDS` | 記錄檔資料夾、同時輸出到 stderr、N 秒後透過 `NSApp.terminate` 正常結束 |
| `SLAPPER_SAFE_MODE=1` | 不改任何系統狀態：警報音量、桌布、闔蓋不睡、相機都只寫記錄；Touch ID、相機、管理員密碼、螢幕錄製的提示都在呼叫之前就拒絕；同時隱含三個 overlay dry run（螢幕閃光、暈車輔助、畫面效果都不開視窗、不擷取螢幕）。`SLAPPER_MUTE=1` 也會讓系統變更變成 no-op。防盜警戒時的「防止閒置睡眠」assertion 照常建立（只屬於這個行程，結束就消失） |
| `SLAPPER_SYSTEM_DRY_RUN=1` | 防盜的系統音量與桌布改用 journal 旁的模擬裝置（`dry-run-volume.json`、`dry-run-desktop.json`），journal 照常先寫、照常還原，模擬裝置還會拒絕沒先寫 journal 的變更；闔蓋不睡永遠不模擬 |
| `SLAPPER_MOTIONCUES_DRY_RUN=1`、`SLAPPER_LIDFX_DRY_RUN=1` | 暈車輔助畫在離屏的 layer、畫面效果用合成的桌面跑完整的 Core Image 管線：不開視窗、不擷取、不檢查螢幕錄製 |
| `SLAPPER_SELFIE_DRY_RUN=1`、`SLAPPER_INTRUDER_DIR`、`SLAPPER_ICLOUD_DIR` | 相機改用產生的圖片；照片與 iCloud 雲碟資料夾改到指定位置（自動化執行沒有指定 iCloud 資料夾時，絕不寫進真正的 iCloud 雲碟） |
| `SLAPPER_RESTORE_JOURNAL` | 還原紀錄的檔案（預設 `<support>/Slapper/restore-journal.json`） |
| `SLAPPER_KEEPAWAKE_DRY_RUN=1` | 只作用在闔蓋不睡的守護行程模式：模擬 `pmset`，可以非 root 執行 |

注入事件的文法（逗號分隔，`@` 後面是秒數）：

| 項目 | 走的路徑 |
|---|---|
| `impact[=0…1]` | 拍打：略過偵測器與 gate 的打字、自己的聲音兩條規則，但不略過「開闔中」、仲裁、冷卻與播放模式 |
| `usb.attach[:vid:pid[:序號]][;屬性…]`、`usb.detach…` | 一筆原始的 USB 插拔（和 IOKit 通知一樣進合併器）。屬性：`name=`、`vendor=`、`class=<hex>`、`hub`、`billboard`、`if=<類別>/<子類別>/<協定>`（可重複）、`port=<匯流排>`。例如 `usb.attach:05e3:0610;hub;port=1@3,usb.attach:0bda:8153;port=1@3.1` 會合併成一次擴充塢 |
| `lid.angle=<度>` | 一筆角度讀數，經過速度估計、開／闔蓋狀態機與吱嘎聲；之後以輪詢頻率重複最新的角度（和真的感測器一樣），而且這次執行不再採用真的角度 |
| `lid.open`、`lid.close` | 現成的開蓋／闔蓋事件（直接進仲裁與音效） |
| `clamshell.close`、`clamshell.open` | 系統的 clamshell 訊息（開／闔蓋狀態機的備援輸入） |
| `power.connect[:瓦數]`、`power.disconnect` | 現成的接上／拔掉事件（直接進充電器規則與仲裁） |
| `power.ac[:瓦數]`、`power.battery` | 一筆電源狀態（經過邊緣偵測：第一筆只當基準） |
| `sleep`、`wake` | 系統的 willSleep／hasPoweredOn |
| `lock`、`unlock` | 螢幕鎖定／解鎖：有 `ScreenLockMonitor` 時走它的注入路徑，`SLAPPER_NO_SENSORS` 時直接交給防盜 |
| `tamper` | 防盜被碰（現成的動作原因，跳過偵測器；狀態機照常判斷穩定期、級數） |
| `accel=<x>:<y>:<z>[:<秒>]` | 模擬加速度計（g，含重力，平放約 `0:0:-1`）：第一筆開始以 100 Hz 產生樣本，和真的感測器走同一條路（拍打偵測、防盜偵測、暈車輔助）；不帶秒數的是新的靜止值，帶秒數的維持那麼久再回到靜止值。只在 `SLAPPER_NO_SENSORS` 時可用 |
| `lowpower.on`、`lowpower.off` | 低電量模式（能源政策：暈車輔助與畫面效果暫停） |

## 進階（需編輯設定檔）

下面這些值介面上沒有開關（或只能清除），要改就直接編輯設定檔。設定存在 UserDefaults `com.biomotion.slapper` 的 `settings.v2`（一份 JSON，存成 data）。讀取時很寬鬆：缺少或錯誤的欄位用預設值，數值會夾回合法範圍。

| 欄位 | 預設 | 範圍 | 說明 |
|---|---|---|---|
| `slap.playModeOverride` | `null` | `random`／`tiered`／`forceOrdered`／`escalation`／`combo` | 所有拍打音效包都用同一種播放方式。介面上只能在「音效包 › 進階」清除 |
| `advanced.arbiterWindow` | 1.5 | 0.25–5 秒 | 這段時間內只播比較重要的那一聲 |
| `advanced.reportIntervalUS` | 1250 | 1250–20000 µs | 拍打模式時加速度計的取樣間隔（1250 µs = 800 Hz；偵測門檻是照 800 Hz 調的） |
| `advanced.audioIdleSuspendOnBattery` | 30 | 5–3600 秒 | 用電池時，音訊引擎閒置多久後暫停 |
| `advanced.audioIdleSuspendOnAC` | 300 | 5–3600 秒 | 接電源時，同上 |
| `antiTheft.armingDelay` | 10 | 0–300 秒 | 介面選單只有 0／5／10／30／60 秒；其他值會自動加進選單 |
| `antiTheft.maxAlarmSeconds` | 120 | 10–600 秒 | 介面選單只有 30 秒／1／2／5／10 分鐘；其他值會自動加進選單 |

音效包的 `manifest.json` 另有幾個只能在檔案裡設定的欄位（見 [ARCHITECTURE.md](ARCHITECTURE.md) §7）：

- `usb.attach.dock`、`usb.detach.dock`：擴充塢（一次接上好幾個裝置）專用的插入、拔除聲；沒有時退回 `usb.attach`／`usb.detach`。匯入時的檔名規則不會產生它們，要自己寫 manifest。
- `contentWarning`：第一次選用或試聽前要先確認的提醒文字。
- `playMode`：這個包預設的播放方式。
- `combo`：連擊的參數（間隔、階級門檻、從第幾階改用重拳、K.O. 規則）。

改設定檔的方法（先從 ✋ 選單按「結束 Slapper」，否則 App 結束時會把自己記得的設定寫回去）：

```bash
defaults export com.biomotion.slapper /tmp/slapper.plist
plutil -extract 'settings\.v2' raw /tmp/slapper.plist | base64 -D > /tmp/settings.json
# 用文字編輯器改 /tmp/settings.json（只改要改的欄位）
plutil -replace 'settings\.v2' -data "$(base64 -i /tmp/settings.json)" /tmp/slapper.plist
defaults import com.biomotion.slapper /tmp/slapper.plist
open ~/Applications/Slapper.app
```

（`settings.v2` 的鍵名有句點，`plutil` 的路徑要寫成 `settings\.v2`。）

## 設定與遷移

- 設定存在 UserDefaults 的 `settings.v2`（一份 JSON）。讀取時很寬鬆：缺少或錯誤的欄位用預設值，不會讓其他設定被重設；數值會夾回合法範圍。
- 第一次啟動 v2 時，如果有第一版的 `settings.v1`，會遷移過來並寫入 `settings.v2`；`settings.v1` 保留不動，退回第一版仍然能用。第一版的 TTS 包 `default` 改成 `whiny`，冷卻時間保留（例如 0.75 秒）。
- 第一版的使用者如果從沒改過設定（沒有 `settings.v1`，只有拍打次數），就用第一版的預設值遷移。遷移過的使用者不會再看到歡迎流程（可以在「設定 › 一般 › 重新顯示歡迎流程…」打開）。
- 全新安裝第一次啟動就會寫入預設的 `settings.v2`，所以之後就算記到了拍打次數，也不會被誤認成第一版的舊使用者。
- 總拍打次數仍然存在 `slapCount`（和第一版相同），「重設所有設定」預設保留它。

## 音效包

- 內建包在 `Resources/Packs/<id>/`：`manifest.json`、音檔（`.caf`）與 `CREDITS.md`（出處與授權）。
- `manifest.json`：`id`、`name`、`groups`（事件鍵 → 檔案清單，依「最溫和 → 最激烈」排序）。v2 的選用欄位：`category`、`playMode`、`escalation`、`combo`、`description`、`symbol`、`contentWarning`、`credits`（見 ARCHITECTURE.md §7）。
- 主要的事件鍵：`slap`（全部 clip）、`slap.tap`／`slap.slap`／`slap.punch`、`combo.hit.light|medium|heavy`、`combo.tier1…8`、`combo.ko`；查找時沿前綴退回（`slap.punch` → `slap`）。
- 只有目前選用的包會解碼到記憶體；換包時會釋放前一個包的快取。預載最多 64 MB（內建的包都遠低於這個量）；很大的匯入包超過的部分在第一次播放時才解碼，解碼後的音效總量超過 128 MB 時，最久沒用的會先釋放。
- 想用自己的聲音：在「設定 › 音效包」拖入資料夾或音檔，或按「匯入…」。檔名（去掉結尾編號）決定分群（`slap-tap_01.wav`、`slap-punch_03.wav`、`Slap Tap (2).mp3`……），其他檔名都進 `slap`。開發時也可以用 `SLAPPER_PACKS_DIR` 指定一個放了 `<id>/manifest.json` 的資料夾。

## 校正偵測門檻

各觸發力道（設定 › 拍打 › 觸發力道）的門檻沿用 MacSlapApp 在 MacBook Pro 上量的數字，**還沒有校正過**。要用你自己的機器錄資料來校正（詳細流程見 [tools/CALIBRATION.md](../tools/CALIBRATION.md)）：

```bash
make calibrate                                                    # tools/calibrate.sh：逐一引導錄製各種情境
make replay ARGS="recordings/<session>/*.csv"                     # 標準（jerk）偵測方式的 5 個錨點（make calibrate 結束時會自動用 --engine both 回放）
make replay ARGS="--engine both --slider 0.25 recordings/<session>/*.csv"   # 標準（jerk）與投票式（vote）對照
```

介面上的「標準（建議）」就是程式裡的 `jerk` 偵測器（振幅＋變化速度），「投票式（實驗性）」是 `vote`（SlapMac 的五種演算法投票）。錄製工具只在本機使用。原始感測器資料可能洩漏打字內容，請不要上傳。

## 安全注意事項

**系統狀態變更**：只有在你打開對應功能時才會改，而且一定先記錄、一定還原。

- 改什麼：警報時的系統輸出音量與靜音（每個被調高的輸出裝置各一筆，含左右聲道）、警戒時每個螢幕的桌布、闔蓋不睡的 `pmset disablesleep`。每一項都先寫進 `~/Library/Application Support/Slapper/restore-journal.json`（權限 0600、原子寫入）再改。警戒期間另外持有一個「防止閒置睡眠」的 power assertion，它只屬於 Slapper 這個行程，結束或當掉時由系統自動釋放，不需要記錄。
- 什麼時候還原：解除防盜、警報逾時（音量）、關掉防盜或對應的選項、結束 Slapper（`applicationWillTerminate`，SIGTERM／SIGINT／SIGHUP 也一樣；順序是警笛 → 音量 → 桌布 → 闔蓋不睡 → 感測器）、以及 Slapper 當掉後的下一次啟動（還原紀錄的擁有者已經不在）。當時沒接上的輸出裝置或螢幕會留在紀錄裡，接回來時（或下一次啟動時）再還原；闔蓋不睡要讀到 `SleepDisabled` 回到 0 才從紀錄刪除。
- 闔蓋不睡的 root 守護行程只會執行 `pmset -a disablesleep 1` 與 `pmset -a disablesleep 0`；Slapper 結束或當掉時它自己會恢復睡眠再離開。
- 相機只在「警戒中且被觸發」時開啟，拍完就關；照片只存在本機與你選擇的 iCloud 雲碟。螢幕錄製的畫面只在闔蓋過程中於記憶體處理，不存檔。
- 自動化檢查一律加 `SLAPPER_SAFE_MODE=1`（或 `SLAPPER_SYSTEM_DRY_RUN=1` 用模擬裝置跑完整流程），不會碰到真正的音量、桌布、睡眠設定與相機。

**感測器**：

- **感測器狀態是全系統共用的**，以最後一個寫入者為準，而且寫入程式被 kill 之後，感測器仍會繼續以 800 Hz 運作（耗電）。
- Slapper 只在需要時喚醒感測器：「拍打模式」開著（800 Hz；闔蓋且會睡眠時、以及防盜在鎖定畫面警戒中時不需要），歡迎流程的拍打測試進行中（800 Hz），防盜倒數中／警戒中／警報中，或暈車輔助在顯示（這兩個只需要 100 Hz）。都沒有時立刻關閉。
- **蓋子角度感測器、USB、電源都是只讀的**：蓋子角度只用 `IOHIDDeviceOpen`（不獨占）＋`GetReport`；USB 與電源只讀 registry、只收通知；系統要睡眠時一定回覆（最多延後 2 秒，讓正在播的闔蓋音效播完）。`Tests/SlapHardwareTests/ReadOnlyGuardTests.swift` 會掃描原始碼擋下任何寫入。
- 結束時（選單「結束 Slapper」、`make stop`、SIGTERM／SIGINT／SIGHUP）會同步把感測器還原：原本是關的就寫回 0；原本有其他程式在用，就恢復成原本的取樣率。不過如果那個程式在這段期間已經把感測器關掉，就不會再寫回它的取樣率（否則會替沒人用的感測器重新開機），而是寫回 0。
- **守護行程（sentinel）**：每次要喚醒感測器之前，Slapper 會先確定有一個子行程在待命（同一個執行檔加上 `--slapper-sentinel` 參數），啟動不了就不喚醒感測器。
  - App 若當掉、被 `kill -9` 或被強制結束，守護行程會把感測器還原，並寫一行記錄到 `~/Library/Logs/Slapper/sentinel.log`。還原規則和正常結束相同。
  - 正常結束時，App 會通知守護行程，讓它直接離開，不再寫入感測器。
  - 守護行程本身被單獨結束（例如在「活動監視器」裡強制結束）時，App 會自動重新啟動一個（30 秒內最多 3 次）。
- **孤兒偵測**：感測器運作期間，Slapper 會在 `~/Library/Application Support/Slapper/sensor-owner.json` 記下自己的 pid 和要還原的值，正常停止時刪除。
  - 如果 App 和守護行程同時被殺掉（例如 `killall -9 Slapper`，兩者的執行檔同名），感測器會一直開著。下次啟動時，Slapper 會發現擁有者已經不在，先把感測器還原，再重新開始。舊的記錄檔要等還原完成後才刪除；還原前就結束的話，記錄會保留到下次啟動再處理。
  - 限制：如果在這段期間有其他程式（例如 SlapMac）開始使用感測器，這次還原也會把它關掉；對方通常會靠自己的看門狗重新喚醒。
- **緊急關閉開關**：
  1. 先在選單關閉「拍打模式」，或結束 Slapper。Slapper 需要感測器時，外部把感測器關掉約 3 秒後，看門狗會把它重新喚醒，所以要先停掉 Slapper。
  2. 確認狀態；只有在 Slapper 已經結束、感測器卻仍在運作時，才執行 `stop`：

  ```bash
  make hwcheck ARGS=status    # 查看感測器狀態，以及是否有其他程式正在使用
  make hwcheck ARGS=stop      # 直接把加速度計關掉（ReportInterval=0）
  ```

- 感測器安全自我檢查（要先結束 Slapper，感測器也要是關閉狀態）：`make hwcheck ARGS=sentinel-test` 確認 App 被 `kill -9` 時守護行程會關掉感測器；`make hwcheck ARGS=restore-test` 確認另一個 App 先關掉感測器後，Slapper 結束或當掉都不會再把它打開。
- 手動確認感測器已關閉：執行 `ioreg -r -c AppleSPUHIDDriver -l -w0`，找到 accel 那一段，`DebugState` 裡的 `_num_events` 在 2 秒內不再增加就代表已關閉。注意：`ReportInterval` 欄位**不會**反映實際的寫入值。
- 螢幕閃光預設關閉；有光敏性癲癇病史的人請不要開啟。
- 記錄檔只記錄判斷結果（峰值 g、等級、略過原因、播放的檔名），**不記錄原始感測器資料**。

## 無聲的自動化檢查

在不動到自己正在用的 Slapper、不出聲、不碰真正設定的前提下檢查新版本：另外組一份 bundle，用獨立的 defaults suite 與資料夾啟動，並讓它自動結束。

```bash
make app HERMETIC=1 DIST=.build/check-dist
make run-muted DIST=.build/check-dist NEW_INSTANCE=1 NO_SENSORS=1 SKIP_ONBOARDING=1 \
     SUITE=com.biomotion.slapper.check SUPPORT_DIR=/tmp/slapper-check LOG_DIR=/tmp/slapper-check/logs AUTOQUIT=12 \
     EVENTS='impact=0.5@3,impact=0.9@5'
# 結束後：
grep -E 'impact|pack loaded|planned|combo|flash|sensor|menu label' /tmp/slapper-check/logs/slapper.log
defaults delete com.biomotion.slapper.check      # 清掉檢查用的設定
```

- 要檢查某個包或模式，先寫入 suite 的 `settings.v2`（部分 JSON 就好，缺的欄位用預設），例如 `defaults write com.biomotion.slapper.check settings.v2 -data $(printf '%s' '{"slap":{"packID":"combo","cooldown":0.3}}' | xxd -p | tr -d '\n')`。
- 檢查螢幕閃光時一定要加 `FLASH_DRY_RUN=1`，記錄會出現 `flash opacity=…`，但不會開任何視窗。
- 拿掉 `NO_SENSORS=1` 會真的喚醒感測器（還原規則同上；若另一個 Slapper 正在使用，結束時會恢復它原本的取樣率），也會開啟開合角度感測器、USB 與電源監聽（都是只讀）。只想看開合角度、不想碰加速度計時，在 suite 裡把 `slap.enabled` 設成 `false`，並打開一個需要角度的功能（例如 `"general":{"menuBarDisplay":"lidAngle"}`）。
- USB、插線震動、蓋子、電源、睡眠的例子：
  - USB：`EVENTS='usb.attach:0781:5581@3,usb.detach:0781:5581@6'` → 記錄 `usb burst attach … rule=… verdict=play`。
  - 插線震動：`EVENTS='impact=0.8@3,usb.attach@3.4,usb.attach@5,impact=0.8@5.5'` → 前兩個都播，最後的拍打 `impact rejected reason=plug jolt`。
  - 開合：`EVENTS='lid.angle=100@2,lid.angle=60@2.5,lid.angle=25@2.8,lid.angle=3@3.2,lid.angle=40@6'`（suite 裡打開 `lid.openCloseEnabled`）→ `lid closed … via=angle` 與 `lid opened`。
  - 電源：`EVENTS='power.connect:96@3,power.disconnect@6'`（打開 `power.enabled`）→ 兩次 `verdict=play`。
  - 睡眠：`EVENTS='sleep@3,usb.attach@4,wake@5,usb.attach@6'` → 兩個 USB 都被壓掉（`asleep`、`wake grace`）。
- 防盜與畫面的例子（一律加 `SAFE=1`；要看 journal 流程再加 `SYSTEM_DRY_RUN=1`，要看 overlay 一定加 `MOTIONCUES_DRY_RUN=1 LIDFX_DRY_RUN=1`）：
  - 防盜：suite 裡 `{"antiTheft":{"enabled":true,"maxAlarmSeconds":10}}`，`EVENTS='accel=0:0:-1@1,lid.angle=110@1,lock@2,accel=0.4:0:-1:0.3@15,lid.angle=103@16.5,tamper@18,unlock@36'` → `idle -> arming`、`arming -> armed`、`armed -> alarming level 1`、`siren level 1 -> 2`、`alarming -> armed (no trigger for 10 s)`、`alarming -> idle (screen unlocked)` 與每一個還原動作；`SYSTEM_DRY_RUN=1` 時還會看到 `journal checked first: original recorded`。
  - 當掉後復原：同樣的設定加 `SYSTEM_DRY_RUN=1`，警報中 `kill -9` 檢查用的那一份，再用同一個 `SUPPORT_DIR` 啟動一次 → `restore journal: dry run: restore journal of dead pid …`、`recovered volume`、`recovered wallpapers: 2 of 2`、`restore journal removed`。
  - 闔蓋不睡：`ACTIONS='keepAwake.on@2'` → `keep-awake: enable refused (SLAPPER_SAFE_MODE); KeepAwakeGuard.enable() not called, no admin prompt`。
  - 暈車輔助＋畫面效果：兩個都打開 → `lid effects paused (motion cues)`；`EVENTS='accel=0:0:-1@1,accel=0:-0.25:-1:1.2@4,lock@8'` → `motion cues moving … (down: accelerating)`、`motion cues paused (screen locked)`。

## 記錄檔

- App：`~/Library/Logs/Slapper/slapper.log`（或 `$SLAPPER_LOG_DIR/slapper.log`）。超過 2 MB 時，會在下次啟動時輪替成 `slapper.log.1`。
  - 每次拍打一行 `impact accepted …`（來源、等級、峰值、音量、檔名、包、播放模式、事件鍵；連擊的連擊數與階級、連拍升級的 level），延遲播放的播報員台詞另起一行 `planned key=combo.tier3 delay=0.20s … length=1.84s`（要等上一句時會註明 `waits for the previous line`，被更新的階級取代時寫 `announcer: the waiting line was superseded`）。
  - 被略過的拍打寫 `impact rejected reason=…`（typing、own playback、lid moving、cooldown、plug jolt、asleep、arbiter window……）。
  - 防盜每次輸入一行（`anti-theft input … phase armed → alarming level=1`）、狀態機的轉換行（`anti-theft armed -> alarming level 1 (motion 0.113 g tilt 0.2°)`）與每一個動作（`overrideSystemVolume: original … journaled, override applied`、`swapWallpaper`、`siren loop start … level=1 gain=0.70`、`restoreWallpaper` …）；還原紀錄的復原寫成 `restore journal: …`；暈車輔助與畫面效果寫狀態變化（`motion cues paused (screen locked)`、`lid effects paused (motion cues)`、`lid effects fold starts at 80.0°`）與每秒最多一行的流動摘要；闔蓋不睡寫成 `keep-awake: …`，守護行程另有 `keepawake-guard.log`。
  - USB、蓋子、電源的每個事件一行決策：`usb burst attach … rule="我的隨身碟" score=14 priority=usbRule sound=… verdict=play`、`lid closed … via=angle angle=30.4° … verdict=play duck creak ×0.3 …`、`power connected … rule=… verdict=…`；吱嘎聲有 `creak loop start／gain=…／stop` 行（最多每秒 4 行）；能源政策的變化寫成 `energy (原因): accelerometer … ; lid sensor …`。
  - 另外有感測器啟動／停止與還原、守護行程、音效包載入與匯入、設定變更、選單列文字等決策行。角度只在第一筆讀數與事件行出現，不記錄連續的原始資料。
- 守護行程：`~/Library/Logs/Slapper/sentinel.log`。
- 硬體層：統一記錄（unified logging）的 subsystem `com.biomotion.slapper`，可以用 `log stream --predicate 'subsystem == "com.biomotion.slapper"'` 查看。

## 專案結構

```
Package.swift                SwiftPM（swift-tools-version 6.0，macOS 14.6）
Makefile                     setup / uninstall / purge / dmg / package（給一般使用）；build / test / app / icon / validate-packs /
                             run / stop / install / calibrate / replay / hwcheck（開發用）
Resources/
  Info.plist                 com.biomotion.slapper，LSUIElement（只出現在選單列），CFBundleIconFile = AppIcon
  AppIcon.icns               App 圖示（make icon 由 tools/make-icon.swift 離屏畫出，提交進 repo）
  Packs/<id>/                內建音效包：manifest.json + .caf + CREDITS.md
Sources/
  SlapCore/                  純 Swift：偵測（jerk、vote、靈敏度）、gate、冷卻、音效包索引與匯入規劃、播放模式、
                             設定 v2、除錯腳本、仲裁、能源政策、開闔／USB／電源規則、防盜狀態機與觸發偵測、
                             暈車輔助與畫面效果的模型（可單元測試）
  SlapHardware/              IOKit：加速度計喚醒與讀取、看門狗、守護行程、HID 閒置時間；蓋子角度感測器、USB、
                             電源與睡眠監聽（只讀）
  SlapAudio/                 AVAudioEngine 多聲部播放、延遲播放、循環音效（吱嘎聲、警笛）、快取回收、音效匯入轉檔、
                             系統輸出音量（只給防盜警報用）
  SlapVisual/                overlay 視窗、Combo 螢幕閃光、暈車輔助、畫面效果、螢幕錄製權限與 ScreenCaptureKit 擷取
  SlapSecurity/              防盜執行器（鎖定偵測、還原紀錄、桌布、Touch ID、AntiTheftController、dry run 模擬裝置）、
                             入侵者自拍、闔蓋不睡的 root 守護行程
  Slapper/                   App 本體
    main.swift               先處理感測器守護行程、闔蓋不睡守護行程與音效包驗證模式，再執行 SlapperApp
    SlapperApp.swift         SwiftUI 場景：MenuBarExtra、歡迎流程視窗、Settings
    AppController.swift      串接感測器 → 偵測 → 播放模式 → 音效，守護行程、螢幕閃光、除錯注入、自動結束
    SlapPipeline.swift       在感測器 queue 上執行：偵測 → gate → 冷卻 → SlapPlanner → 播放
    Model/                   SlapperModel（介面狀態與動作）、環境變數、共用型別
    Coordinators/            EventHub（事件佇列、仲裁、事件音效）、開闔／USB／電源協調器、防盜協調器（警笛、音量、
                             桌布、自拍、闔蓋不睡）、畫面協調器（暈車輔助、畫面效果）、感測器資料分送、音效包服務、
                             除錯動作、音效包驗證指令
    UI/                      選單面板、設定分頁、歡迎流程
    SensorOwnerMarker.swift  孤兒偵測用的擁有者記錄（pid、要還原的值）
    SettingsStore.swift      KeyValueStore 與第一版 settings.v1 的解碼（遷移用）
    LoginItemController.swift 登入時自動打開（SMAppService.mainApp）
    LineLogger.swift         簡單的行記錄器
    Strings.swift            介面文字與格式化
  slapper-replay/            CLI：用錄好的資料重跑偵測器（校正門檻，jerk／vote 對照）
  slapper-hwcheck/           CLI：感測器診斷與緊急關閉
Tests/                       Swift Testing（import Testing）；SlapperTests 測 App target（協調器、pipeline、model、
                             離屏渲染的畫面，不出聲、不開視窗）
tools/calibrate.sh           引導式錄製流程
tools/make-icon.swift        畫 App 圖示（離屏，不開視窗）
probe-kit/                   開發前用來量測感測器、USB 與音訊行為的小工具
docs/                        功能與開關一覽、開發說明、架構
```

程式註解、測試和少數檔名裡會看到開發時的代號，意思如下：

| 代號 | 意思 |
|---|---|
| M1 | 第一版（只有拍打功能），不是 Apple 的 M1 晶片 |
| phase A | 拍打、播放模式、音效包、設定 |
| phase B | USB、蓋子、充電器 |
| phase C | 防盜、暈車輔助、畫面效果 |
| WP1–WP3，以及 A-app、C-ui 這類名稱 | 當時的工作分段，現在沒有特別意義 |

## 只用 Command Line Tools 開發的注意事項

- macOS 27 SDK 的 `@State`、`@Entry`、`#Preview` 都是 macro，但 CLT 沒有附對應的 plugin。這個專案改用 `@Observable` model 加 `@Bindable`；需要 view 內部狀態時，寫成 `private let x = State(initialValue: …)`。
- 測試只能用 Swift Testing，CLT 沒有 XCTest。CLT 的 SwiftPM 偶爾會漏傳 `TestingMacros` plugin 的路徑（錯誤訊息：`plugin for module 'TestingMacros' not found`，多半在增量重建時出現），所以請用 `make test`（`HERMETIC` 預設就是 1），它會自動加上 `-Xswiftc -plugin-path -Xswiftc <CLT>/usr/lib/swift/host/plugins/testing`。直接執行 `swift test` 時請自行加上這組參數。測試檔也請先 `import Foundation` 再 `import Testing`。
- SwiftPM 會把執行檔的 SDK 版本標成部署目標（14.6），所以 Makefile 會用 `vtool` 改回實際的 SDK 版本。

## 各功能的實作細節

各功能實際的行為與參數。開關的位置和預設值以 [FEATURES.md](FEATURES.md) 為準。

### 拍打、音效包、播放方式

- **拍打偵測**：以 800 Hz 讀取內建加速度計（SPU / Bosch IMU），分成**輕拍**、**拍打**、**重擊**三種力道。兩種偵測方式（設定 › 拍打 › 進階 › 偵測方式）：
  - **jerk**（預設，介面上叫「標準（建議）」）：振幅＋變化速度（jerk）偵測器。門檻沿用 MacBook Pro 上的數字，還沒有校正過。
  - **vote**（介面上叫「投票式（實驗性）」）：SlapMac 的「5 種演算法投票」（高通濾波後 STA/LTA ×3、CUSUM、kurtosis、peak/MAD）。
- **觸發力道滑桿**：0…1 連續滑桿（左「輕輕碰就響」、右「用力拍才響」），讀數是離滑桿最近的錨點：很輕／輕／中等／用力／很用力（第一版的五個 preset 剛好落在 0／0.25／0.5／0.75／1）。g 值只在「拍打 › 進階 › 目前門檻」顯示。
- **冷卻時間**：0.1–3.0 秒（預設 1.0 秒）。冷卻中的拍打不播放也不計數。
- **音量**：主音量管所有聲音（含開始／解除警戒的提示音），只有防盜警笛例外；「依力道調整音量」（設定 › 拍打 › 調整）讓拍打依力道用 log 曲線調整音量，關掉時每一下都用同樣的音量。
- **排除誤觸**（第一版）：打字或使用觸控板的瞬間只接受重擊（可在設定關掉打字時不算拍打）；自己正在播放音效時拉高門檻。
- **音效包**：14 個包，全部來自開放素材庫（出處在各包的 `CREDITS.md`）。
  - 語音：`whiny`（哭哭哀怨，預設）、`man`、`scream`（連拍升級）、`gentleman`。
  - 效果：`goat`、`metal`、`fart`、`cartoon`、`animals`。
  - 連擊：`combo`（打擊音、8 階播報員、K.O.）。
  - 事件（USB、蓋子、充電器、防盜用）：`creak`、`lid`、`usb`、`alarm`。
- **播放方式**：每個包有自己的方式，也可以在「音效包」分頁改（各包）；全域覆寫只能編輯設定檔（見「進階（需編輯設定檔）」）。
  - `random`（隨機）：不會連續重複。
  - `tiered`（輕重分組）：輕拍、拍打、重擊各用一組聲音（第一版的行為）。
  - `forceOrdered`（越用力越激烈）：力道對應排好序的位置，輕拍溫和、重擊激烈。
  - `escalation`（連拍升級）：連續拍打一路升級，停手後慢慢降回來（半衰期 30 秒，5 分鐘沒拍就從頭開始）。
  - `combo`（連擊）：2 秒內連續拍打累積連擊數；達到門檻時 +200 ms 播報員喊出階級；最高連擊改用重拳；連擊中斷（2 秒沒拍）時播 K.O.。播報員一次只喊一句：上一句還沒喊完時，新的階級會等它喊完，期間又升級的話只喊最新的那一階；播報員音量固定（約主音量的 0.7），不隨力道變化。冷卻時間超過 2 秒時連擊無法累積（設定頁會提醒）。關掉「拍打模式」時，連擊直接結束、還沒喊的台詞取消。可以搭配全螢幕的螢幕閃光（**預設關閉**，開啟前會先顯示光敏性警告；每秒最多 3 次、不透明度上限 0.6、尊重「減少動態效果」）。
- **自訂音效**：把資料夾或音檔拖到「設定 › 音效包」，依檔名（去掉結尾編號）分群（例如 `slap-punch_03.wav` → 重擊、`usb_attach.mp3` → USB 插入），轉成 48 kHz CAF、修掉頭尾靜音、響度正規化，存在 `~/Library/Application Support/Slapper/Packs/`。匯入的包可以移到垃圾桶。
- **選單列**：手掌圖示＋總拍打次數（例如「✋ 400」）、蓋子角度，或只顯示圖示。選單面板分成聲音、防盜、畫面三組，每個功能一個開關和一個 › 設定連結；下面是主音量、提醒橫幅、拍打次數（可歸零，會先確認）、本次啟動、最近一次、測試音效、設定、結束。防盜在倒數中、警戒中或警報中時，結束前會先確認（結束也會解除警戒）。
- **設定視窗**：一般、拍打、音效包、USB、蓋子、充電器、防盜、暈車輔助、畫面效果、關於（和選單面板同樣的順序）。每個模式分頁第一個是和選單同名的主開關，關著時只顯示它和一句說明；其他選項收在最後一個「進階」（預設收起）。開發者用的數據在「關於 › 診斷資訊（開發用）」。
- **重設所有設定**：回到預設值，保留歡迎流程的狀態；拍打次數預設保留，可以勾選一併清除。
- **歡迎流程**：第一次啟動時打開：歡迎 → 開始之前（主音量、光敏性；有音效包附內容提醒時才提內容）→ 用途（拍打／防盜／兩者）→ 拍打測試（即時力道條，拍到一下就通過，可略過；選「防盜」時跳過）→ 完成。不會要求任何權限。從「設定 › 一般」重走時，用途依目前的開關預選，不改選就完成的話兩個開關都不變。
- **感測器安全**（第一版，規則不變）：沒有任何功能需要時立刻關閉感測器；結束或當掉時由 App 或守護行程把感測器還原（見[安全注意事項](#安全注意事項)）。

### 蓋子、USB、充電器、事件仲裁

- **蓋子角度感測器**（las，只讀）：用 `GetReport` 讀取鉸鏈角度（0.01°），靜止時每秒 10 次，蓋子在動、低於 70° 或開著吱嘎聲時每秒 30 次；沒有任何功能需要角度時就不讀。感測器只開啟、讀取，從不寫入。沒有這個感測器的 Mac 會隱藏開闔相關的功能。
- **蓋子吱嘎聲**（Lid Creak）：依開闔速度控制循環音效的音量與音高（慢慢推最大聲、快甩幾乎沒聲音、停下來 0.5 秒後停止），參數照 LidAngleSensor 的 CreakAudioEngine。
- **開蓋／闔蓋音效**：遲滯狀態機。闔蓋時角度往下穿越觸發角度（預設 30°，速度要夠快）就播，快闔時會提前一筆讀數觸發，讓音效在螢幕關掉前播出；中途放棄不出聲；開蓋要往上穿越開蓋觸發角度（預設 20°）。很慢的闔蓋由系統的 clamshell 訊息補上。播放開蓋／闔蓋音效時吱嘎聲會降到 30%。喚醒後的開蓋音效會過濾 dark wake。
- **USB 插拔音效**（USB Moaner）：插入、拔除都出聲；同一個連接埠 450 ms 內的裝置合併成一次（擴充塢只響一聲）；1.5 秒內拔了又插（重新列舉）不出聲；啟動後 2 秒、喚醒後 4 秒內不出聲。預設「插拔時播：拍打音效包的聲音」（和 SlapMac 一樣：同樣的語音包），也可以改成內建 USB 提示音或指定音效包；插入、拔除可以各自關掉。
- **依 USB 裝置自訂音效**：規則依序比對序號 > 產品 ID > 廠商 ID > 名稱／類別 > 預設；每條規則有插入、拔除兩個音效與音量。「學習下一個裝置」會把下一個插入的裝置做成預填好的規則；「最近插入的裝置」也能一鍵建立規則。可以設定沒有規則的裝置是否出聲。
- **充電器音效**：接上／拔掉電源時出聲（第一筆狀態只當基準；狀態要穩定 0.3 秒才算數，所以接觸彈跳只響一次、插上又立刻拔掉不出聲）；充電器規則依瓦數範圍、名稱、充電器代碼比對，第一條符合的規則勝出。
- **事件仲裁**：所有模式可以同時開。插拔線材後 1.5 秒內的拍打視為插線震動不出聲（可選「稍微延後拍打聲」0–300 ms，連插線前的那一下也能壓掉）；兩個事件音效至少相隔 0.25 秒；1.5 秒內只播優先序最高的（USB 規則 > USB 類別 > 開／闔蓋 > 充電器 > 拍打 > USB 預設）；睡眠中全部不出聲。
- **開闔蓋子時不算拍打**：蓋子在動時，只接受 1.5 g 以上的重擊（設定 › 拍打 › 進階 › 開闔蓋子時不算拍打）。
- **能源政策**：加速度計在「拍打模式」或拍打測試需要時以 800 Hz 運作，防盜警戒與暈車輔助則需要至少 100 Hz（闔蓋且會睡眠時，拍打不需要感測器；接著螢幕的闔蓋模式照常運作）；睡眠由第一版的機制處理（睡眠中感測器本來就停，喚醒後由服務自己重新喚醒）。USB 監聽在 USB 插拔音效、拍打模式（插線震動防護）或防盜的「插拔 USB 裝置時觸發」開著時運作；電源與睡眠監聽一直開著（只收通知）。
- **選單列**：可以改成顯示即時角度（例如「✋ 105°」）。

### 防盜、暈車輔助、畫面效果

- **防盜模式**（Anti-Theft）：和拍打模式各自獨立。鎖定螢幕後等「開始前等待」（0／5／10／30／60 秒，預設 10）才開始偵測，開始後的前 2 秒也不算；也可以按「立即開始警戒」不鎖定就警戒。偵測來源：加速度（重力移除後的線性加速度與傾斜角，防盜專用的靈敏度）、蓋子角度變化 5° 以上，以及選用的拔充電器、插拔 USB。被碰到時立刻響警笛（3 種警笛，或用拍打音效包最激烈的聲音循環），之後每再被碰一次（間隔 ≥ 1 秒）大聲一級，最多 4 級；最後一次被碰之後過了「最長警報時間」（10 秒–10 分鐘，預設 2 分鐘）自動停並回到警戒。警報中其他模式的聲音全部壓掉。
- **提高系統音量並取消靜音**：警報時把預設輸出調到至少 75% 並取消靜音；原本的值先寫進還原紀錄，解除、逾時、結束、當掉後下次啟動都會還原。
- **鎖定畫面桌布**：警戒時把每一個螢幕的桌布換成 Slapper 自己畫的「ALARM ACTIVE／請勿移動」（或你選的圖片），每個螢幕的原圖都先記錄，解除時逐一還原；你在這之間自己換過的桌布不會被改回去。
- **解除**：在鎖定畫面用 Touch ID 或密碼解鎖就解除；沒鎖定時按「解除警戒…」並用 Touch ID／密碼確認。警戒中要關掉防盜模式也要先確認。
- **入侵者自拍**（Selfie of Shame）：被觸發時用內建前鏡頭拍 3 張（張數 1–10、間隔 0.5–10 秒），存在 `~/Pictures/Slapper/Intruders/`（檔名 `yyyyMMdd-HHmmss-n.jpg`，權限 0600），可選複製到 iCloud 雲碟 `Slapper/Intruders/`。不錄影、不做人臉辨識；只在打開開關時詢問一次相機權限。
- **闔蓋不睡**（實驗性）：打開時輸入一次管理員密碼，root 守護行程執行 `pmset -a disablesleep 1`，闔上蓋子 Mac 也不睡，防盜能繼續偵測（例如放進包包）。關閉開關或防盜模式、結束 Slapper、Slapper 當掉、電量低於 15% 或過熱時自動恢復睡眠；打開期間不只警戒時，平常闔上蓋子 Mac 也不會睡眠。授權只在這次執行有效。
- **暈車輔助**（Vehicle Motion Cues）：內建螢幕左右兩側點擊穿透的窄帶，點隨車子加速往下流、煞車往上流、轉彎往側邊流。外觀熔岩、冰晶、信標、簡約（依背景亮度選黑白，需要螢幕錄製）；大小、分布範圍、明顯程度、每側點數、溫和／平衡／靈敏、水平與垂直反向、重新校正、恢復預設。靜止時 0 fps。
- **畫面效果**（Lid Effects）：慢慢闔上蓋子時桌面往後傾、上緣變模糊、變暗（流動 Drift／暮色 Dusk／薄霧 Mist；舊設定存的「無」在打開畫面效果時改成流動），預設或自訂（傾斜、模糊、陰影 0–200%）、從幾度開始摺疊。需要螢幕錄製；只在闔蓋過程中擷取，畫面不存檔。暈車輔助開著時摺疊暫停（SlapMac 的規則）。
- **提示音**：開始警戒、解除警戒時各播一個短音（跟著主音量，可以在「防盜 › 警報」關掉）；只有真的警戒過才播解除音，倒數中解鎖不播。
- **還原紀錄**：所有系統狀態變更（警報音量、每個螢幕的桌布、闔蓋不睡）都先寫進 `~/Library/Application Support/Slapper/restore-journal.json` 再改，一定還原（見[安全注意事項](#安全注意事項)）。
