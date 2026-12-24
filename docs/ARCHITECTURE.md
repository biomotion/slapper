# Slapper 架構

> 這份文件說明各子系統怎麼設計、為什麼這樣設計。功能與開關見 [FEATURES.md](FEATURES.md)，建置與除錯見 [DEVELOPMENT.md](DEVELOPMENT.md)。
> 文中的「第一版」指本專案最早只有拍打功能的版本，「v2」指目前的版本。「實測」都來自同一台 MacBook Air M5（macOS 27.0.1），其他機型沒有驗證過；量測方法和結果在 `probe-kit/` 各資料夾的 README。
> 程式裡沿用 SlapMac 的英文功能名：Slap Mode＝拍打模式、USB Moaner＝USB 插拔音效、Lid Creak＝蓋子吱嘎聲、Anti-Theft＝防盜模式、Selfie of Shame＝入侵者自拍、Keep Awake With Lid Closed＝闔蓋不睡、Motion Cues＝暈車輔助、Lid Effects＝畫面效果。

---

## 1. 設計原則

1. **模仿功能，不複製素材**：所有音效來自開放素材庫（CC0、CC BY、CC BY-SA，出處寫在各包的 `CREDITS.md`）。不用 SlapMac 的音檔、logo 或圖像。
2. **純邏輯放在 SlapCore**：偵測、播放模式、仲裁、開合狀態機、USB 規則、防盜狀態機、Motion Cues 物理、Lid Effects 數學，全部是可單元測試的純 Swift 值型別。硬體、音訊、畫面只負責輸入與輸出。
3. **一個事件模型**：所有來源都轉成 `SlapEvent`，經過同一個 `EventArbiter`。只有拍打的熱路徑為了延遲而例外（見 §4.1）。
4. **安全優先於功能**：加速度計有嚴格的擁有權規則（§5.1、§11）；開合角度感測器只讀不寫；任何系統狀態變更（音量、桌布、睡眠）都先寫 journal、一定還原（§11）。
5. **權限只在使用者動作時要**：螢幕錄製、相機、管理員密碼，都在使用者按下開關或按鈕時才詢問，不會在背景或鎖定畫面時跳出（§10）。
6. **省電**：感測器與 overlay 依需求開關，沒有功能需要時一律關閉（§12）。
7. **只用 Command Line Tools**：不用 `@State`／`@Entry`／`#Preview` macro，測試用 Swift Testing（見 DEVELOPMENT.md）。

---

## 2. 模組配置

```
                          ┌──────────────────────────── Slapper（App，SwiftUI MenuBarExtra）────────────────────────────┐
                          │ SlapperModel（@Observable）  AppController  Coordinators（EventHub、Lid/USB/Power/AntiTheft…） │
                          │ UI：MenuPanel、Settings 分頁、Onboarding                                                         │
                          └──────┬──────────────┬──────────────┬──────────────┬──────────────┬────────────────────────────┘
                                 │              │              │              │              │
                         SlapHardware      SlapAudio      SlapVisual     SlapSecurity        │
                         (IOKit, v5)      (AVFAudio, v5)  (AppKit/SCK, v5) (Lock/Journal/… v5)│
                                 │              │              │              │              │
                                 └──────────────┴──────┬───────┴──────────────┴──────────────┘
                                                       ▼
                                                   SlapCore（純 Swift，Swift 6 模式）
```

| 模組 | 內容 | 語言模式 | 依賴 |
|---|---|---|---|
| `SlapCore` | 契約型別（`ContractsV2/`）、偵測（`Detection/`）、音效包（`Packs/`）、播放模式（`Play/`）、仲裁（`Arbiter/`）、能源政策（`Energy/`）、開合（`Lid/`）、USB（`USB/`）、電源（`Power/`）、防盜（`Security/`）、Motion Cues（`MotionCues/`）、Lid Effects（`LidEffects/`）、設定（`Settings/`）、除錯腳本（`Debug/`） | Swift 6 | 無 |
| `SlapHardware` | 加速度計（`AccelDriver`、`AccelerometerService`、`SensorSentinel`、`HIDActivity`）＋ `Lid/LidAngleService`（只讀）、`Power/SystemPowerMonitor`、`Power/PowerSourceMonitor`、`USB/USBDeviceMonitor` | Swift 5 | SlapCore |
| `SlapAudio` | `SoundEngine`、`AudioDecoder` ＋ `Scheduling/`（延遲播放、快取回收）、`Loops/`（creak、警笛）、`Import/`（匯入轉檔、正規化）、`System/SystemOutputVolume`（警報用） | Swift 5 | SlapCore |
| `SlapVisual` | `Overlay/`（點擊穿透的 overlay 視窗）、`Flash/`（Combo 閃屏）、`MotionCues/`、`LidEffects/`、`Capture/`（螢幕錄製權限、ScreenCaptureKit） | Swift 5 | SlapCore |
| `SlapSecurity` | `Lock/`（鎖定偵測）、`Journal/`（還原紀錄）、`Wallpaper/`、`Camera/`（Selfie of Shame）、`KeepAwake/`（闔蓋不睡）、`Auth/`（Touch ID／密碼）、`AntiTheft/`（防盜執行器） | Swift 5 | SlapCore |
| `Slapper` | App：模型、控制器、協調器、UI | Swift 6 | 以上全部 |
| `slapper-replay` | 用錄好的 trace 跑偵測器（jerk／vote 比較） | Swift 6 | SlapCore |
| `slapper-hwcheck` | 感測器診斷：加速度計，以及 `lid`、`usb`、`power` 只讀子命令 | Swift 5 | SlapCore、SlapHardware |

測試目標：每個模組一個（`SlapCoreTests`、`SlapAudioTests`、`SlapHardwareTests`、`SlapVisualTests`、`SlapSecurityTests`），外加 `SlapperTests`（`@testable import Slapper`：協調器、pipeline、model 與離屏渲染的畫面）。

SlapCore 與 App 以外的模組用 Swift 5 語言模式：IOKit、ScreenCaptureKit、AVCapture 的 C callback 與 delegate 在 Swift 6 嚴格並行檢查下很難寫；公開 API 仍然標好 `@MainActor` 與 `Sendable`。

---

## 3. 統一事件模型

定義在 `Sources/SlapCore/ContractsV2/Events.swift`。

```swift
public struct SlapEvent { var id: UInt64; var time: Double; var source: EventSource; var kind: SlapEventKind }

public enum SlapEventKind {
    case impact(ImpactEvent)                              // 偵測器發出且 gate 接受的拍打
    case lid(LidTransition, angle: Double?, via: LidTriggerSource)   // 開蓋／闔蓋（角度或 clamshell 訊號）
    case usb(USBBurst)                                    // 合併後的一次插拔（擴充塢只算一次）
    case power(PowerEdge, PowerAdapterInfo?)              // 充電器接上／拔除
    case screenLock(locked: Bool)
    case sleep(SleepEdge)                                 // willSleep / didWake
    case tamper(TamperReason)                             // 防盜武裝中被碰
}
```

- 時間一律是 `MonotonicClock` 秒（和 IOHID 報文的 timestamp 同一個時鐘）。拍打用觸發時間，不是發出時間。
- 連續資料**不是**事件：加速度樣本（`IMUSample`）、開合角度（`LidReading`）透過各自服務的 callback 直接送給需要的消費者（偵測器、creak、Lid Effects、Motion Cues、Tamper 偵測），不經過 EventHub，避免 10–800 Hz 的資料流塞滿事件佇列。
- 每個來源在自己的佇列上把原始 callback 轉成 `SlapEvent`，再非同步交給 App 的 `EventHub`（序列佇列 `slapper.events`，QoS userInitiated）。`EventHub` 指派遞增的 `id`，依序交給各模式處理器與仲裁器。

| 來源 | 原始訊號 | 轉換位置 | 事件 |
|---|---|---|---|
| 加速度計 | 800 Hz 樣本 | `SlapPipeline`（加速度計佇列） | `impact` |
| 開合角度 | 10–30 Hz GetReport | `LidCoordinator`（las 佇列）：`LidMotionEstimator` → `LidOpenCloseDetector` | `lid` |
| Clamshell | `0xE0034100` | `SystemPowerMonitor` → `LidOpenCloseDetector.clamshell` | `lid`（via: .clamshell） |
| USB | IOUSBHostDevice 通知 | `USBCoordinator`（USB 佇列）：`USBBurstCoalescer` | `usb` |
| 電源 | `kIOPSNotifyPowerSource` | `PowerCoordinator`：`PowerEdgeDetector` | `power` |
| 睡眠 | IORegisterForSystemPower | `SystemPowerMonitor` | `sleep` |
| 鎖定 | `com.apple.screenIsLocked/Unlocked` | `ScreenLockMonitor`（main）→ `AntiTheftCoordinator` | `screenLock`（直接交給防盜，不經過 EventHub） |
| 防盜 | 加速度樣本、開合角度 | `TamperPipeline`（加速度計佇列＋las 佇列共用一把鎖的 `TamperDetector`）→ main | `tamper`（直接交給防盜） |
| 除錯 | `SLAPPER_DEBUG_EVENTS` | `DebugEventScript` | 任一種；`lock`／`unlock` 走 `ScreenLockMonitor.inject`（沒有 monitor 時直接進協調器），`tamper` 跳過偵測器，`accel=` 產生 100 Hz 的模擬樣本 |

USB burst 與拔充電器的事件仍然經過 EventHub（照常仲裁、出聲），同時也交給防盜當觸發來源（`onAntiTheftTrigger`，只在 armed／alarming 且對應開關打開時才算）。

---

## 4. 模式路由與仲裁

每個模式在 App 裡是一個處理器，把事件變成「要播什麼／要顯示什麼」：

| 模式 | 輸入 | 純邏輯 | 輸出 |
|---|---|---|---|
| Slap Mode | `impact` | `SlapPlanner`（random／tiered／forceOrdered／escalation／combo） | `PlannedSound`（含延遲的播報員台詞）、`FlashIntent` |
| USB Moaner | `usb` | `USBRuleEngine.decide`（裝置規則 → 預設） | `PlannedSound`（優先序 usbRule／usbCategory／usbDefault） |
| Lid Creak | `LidReading` 串流 | `CreakModel` | loop 的 gain／rate 目標 |
| 開／闔蓋音效 | `lid` | `LidOpenCloseDetector` | `PlannedSound`（lidDiscrete），並讓 creak 讓位（duck） |
| 充電器 | `power` | `ChargerRuleEngine.sound` | `PlannedSound`（power） |
| Anti-Theft | `screenLock`、`tamper`、`usb`、`power`、使用者動作 | `AntiTheftMachine` | `AntiTheftAction`（警笛、音量、桌布、自拍、闔蓋不睡） |
| Motion Cues | `IMUSample` 串流 | `MotionCueModel` | `MotionCueFrame` |
| Lid Effects | `LidReading` 串流 | `LidEffectModel` | `LidEffectFrame` |

所有模式可以同時開啟（SlapMac 1.2.1 起的行為）。唯一的互斥：Motion Cues 開著時，Lid Effects 的摺疊暫停（SlapMac 官方行為）。

### 4.1 仲裁規則（`EventArbiter`，純值型別）

App 用一個 lock 包住同一個 `EventArbiter`，讓加速度計佇列（拍打）和事件佇列（其他）共用。規則依序判斷：

1. **警報中**：除了 `.alarm`、`.preview` 以外全部壓掉。警報開始時也取消尚未播出的播報員台詞（`SoundEngine.cancelDelayed`）和 combo 閃屏。
2. **睡眠中**（willSleep 到 didWake）一律壓掉；啟動後 2 s、喚醒後 4 s 內的 USB／電源／開合事件也壓掉（開蓋除外；開機時擴充塢還在列舉、喚醒時的重新列舉）。
3. **插線震動**：USB／電源事件之後 1.5 s 內的拍打壓掉（`plugImpactSuppression`）。插線的物理震動通常比 USB 列舉早，所以震動產生的拍打可能已經播了；這時 USB 音效照樣會播（優先序較高，見規則 5 的「升級」）。可選的「稍微延後拍打聲」（`impactLookahead`，0–300 ms，預設 0）能連插線前的那一下也壓掉，代價是拍打聲變慢。
4. **最小間隔**：兩個離散音效至少相隔 0.25 s。
5. **視窗**：1.5 s 視窗內只播優先序最高的；後來的更高優先序仍然會播（升級），相同或更低的丟掉。

拍打熱路徑：`SlapPipeline` 在加速度計佇列上先呼叫非突變的 `impactSuppression(at:)`，通過後再走 cooldown、`SlapPlanner`，最後 `admit` 記錄。這樣拍打的延遲維持在約 17 ms，不經過事件佇列。

優先序（`SoundPriority`）：`alarm 1000` > `preview 500` > `usbRule 100` > `usbCategory 50` > `lidDiscrete 45` > `power 40` > `impact 30` > `usbDefault 20` > `portGeneric 10`。

### 4.2 聲音的共存

- **creak 與開／闔蓋音效**：creak 是連續 loop，開／闔蓋是單次。單次音效播出時 creak 降到 30%（`duckLoop`），之後淡回（`duckCreakDuringOpenClose`）。
- **Combo 播報員**：屬於 Slap Mode 自己的計畫（`PlannedSound.delay = 0.2 s`），不另外仲裁，但警報開始時會取消。
- **自己的聲音觸發拍打**：播放期間（到 `busyUntil`）拉高門檻；loop（creak、警笛）不延長 `busyUntil`，改由 `loopsAudibleUntil` 讓 gate 判斷，否則 creak 會讓拍打完全失效。

---

## 5. 各子系統

### 5.1 加速度計擁有權與需求

只有 `AppController.startSensor/stopSensor` 和 `AccelerometerService.setInterval` 會寫 `ReportInterval`；每次喚醒前一定先確保守護行程（sentinel）在；owner marker 處理孤兒；結束時同步還原。

什麼時候需要感測器，由 `EnergyPolicy.accel(settings, context)` 決定：

| 原因 | 取樣間隔 |
|---|---|
| Slap Mode 開著（沒睡眠、沒闔蓋，而且不是「防盜倒數中／警戒中／警報中＋螢幕鎖定」） | 1250 µs（800 Hz，偵測器門檻假設這個取樣率） |
| Onboarding 的拍打測試 | 1250 µs |
| Anti-Theft 武裝中／警報中 | 至少 10000 µs（100 Hz） |
| Motion Cues 開著（未鎖定） | 至少 10000 µs |

取最小間隔；沒有任何原因就關。間隔變更走 `setInterval`。偵測器的 jerk 門檻和取樣率有關，所以只要 Slap Mode 在跑就固定 800 Hz；其他消費者自己降頻（Motion Cues 平滑到 60 Hz，Tamper 以 100 Hz 判斷）。樣本由 `SlapPipeline` 在同一個佇列上分送給各消費者。防盜在鎖定畫面武裝時（以及闔蓋時）拍打偵測器暫停（`EnergyPolicy.slapDetectorRuns` → `SlapPipeline.setDetectorWanted`），因為這時任何碰觸都是 tamper、警報中拍打聲本來就被壓掉；感測器只以防盜的 100 Hz 運作，可能長達數小時的武裝期間不必付 800 Hz 的成本。偵測器恢復時重新開始（重力估計與噪音底已過期）。

### 5.2 拍打偵測

- **jerk 引擎（預設）**：`ImpactDetector`，振幅加 jerk，門檻隨噪音底調整。設計和初始門檻參考 MacSlapApp，門檻是在 MacBook Pro 上量的，還沒有校正過（見 [tools/CALIBRATION.md](../tools/CALIBRATION.md)）。
- **vote 引擎（選用）**：`VotingImpactDetector`，照 spank／taigrr `detector.go` 的五種演算法：高通濾波後，STA/LTA（3 個時間尺度）、CUSUM、kurtosis、peak/MAD 投票。`detector.go` 以 100 Hz 的樣本數定義視窗，v2 一律換成秒，所以在 800 Hz 也成立。兩個引擎都輸出同樣語意的 `ImpactEvent`，所以 gate、cooldown、播放模式不必知道是哪一個。
- **靈敏度滑桿**（`SensitivityScale`）：0…1，左邊最靈敏（「輕輕碰就響」），右邊最鈍（「用力拍才響」）。第一版的五個 preset 剛好落在 0、0.25、0.5、0.75、1，在這些點上完全重現 preset，中間用幾何（log-linear）內插。介面平常只顯示很輕～很用力，g 值（`thresholdG`：jerk 引擎約 0.15–1.10 g，vote 引擎 0.02–1.0 g）放在「進階 › 目前門檻」。這裡的 g 是重力移除後的峰值，和 SlapMac 網頁 demo 的 0.001–0.100 g 不是同一個尺度，不能直接比較。
- **gate**：打字、自己的聲音；v2 加上「開合中」：`DetectorContext.lidMoving` 為 true 時只接受 ≥ `GateConfig.lidOverrideG`（1.5 g）的重擊（由 `LidMotionEstimator.isMoving` 提供，受 `advanced.lidMotionGuard` 控制）。關閉打字防護（`advanced.typingGuard = false`）時把 `typingWindow` 設成 −∞。
- **cooldown**：0.1–3.0 s 滑桿（SlapMac demo 範圍，預設 1.0 s）。冷卻中的拍打不播也不計數。

### 5.3 音訊

- **單次音效**：8 聲部池（player → varispeed → mixer），預先 `play()`，觸發只做 `scheduleBuffer(.interrupts)`。
- **延遲播放**（`Scheduling/`）：`play(_:after:channel:)` 用音訊佇列上的 `DispatchSourceTimer`（≤ 5 ms leeway），可依 channel 取消。給 combo 播報員（+200 ms）用。
- **loop**（`Loops/`）：專用聲部，不在單次音效池裡，拍打不會搶走警笛。`startLoop`／`updateLoop`（gain、rate 用一階平滑 ramp，≤ 100 Hz 更新）／`stopLoop`（淡出）／`duckLoop`。
- **記憶體**：解碼後每秒 ≈375 KB。只預載「目前啟用的模式用到的包」，切換時 `evictCache`。全部 14 個包都載入大約 100 MB，所以不這樣做。預載上限 64 MB（`PackService.preloadBudgetBytes`），其餘 clip 第一次播放時才解碼；`SoundEngine.cacheLimitBytes`（App 設 128 MB）超過時以 LRU 釋放（不釋放剛解碼的、也不釋放等待中的延遲播放要用的）。
- **靜音**：`SLAPPER_MUTE=1` 讓主 mixer 輸出位元級的靜音，loop 和延遲播放也一樣。
- **系統音量**：`SystemOutputVolume` 只給防盜警報用，先寫 journal 再改，一定還原。

### 5.4 開合角度（只讀）

- `LidAngleService`：用 IOHIDManager 比對 `{VID 0x05AC, PID 0x8104, PrimaryUsagePage 0x20, PrimaryUsage 0x8A}`，`kIOHIDOptionsTypeNone` 開啟，在私有序列佇列上用 `DispatchSourceTimer` 輪詢 `GetReport(Feature, 7)`（0.01°）；失敗時退回 ID 1（整數度）。GetReport 約 1 ms，是同步 IPC，絕不在 main thread。靜止時 report 7 每 100 ms 更新（10 Hz），所以靜止時輪詢 10 Hz 就夠；移動中、角度 < 70°、或 creak／Lid Effects 需要平滑追蹤時提高到 30 Hz（`EnergyPolicy.lid`）。移動中的實際更新率還沒有量過（可以用 `probe-kit/lid/lid_logger` 量）。免費的 1 Hz input report 可當「蓋子動了」的喚醒訊號。
- `LidMotionEstimator`：只用「值有變化」的讀數算速度（最小平方斜率，視窗 0.25 s），重複值不縮短視窗。
- `LidOpenCloseDetector`（SlapMac 沒有的功能）：遲滯狀態機（`Sources/SlapCore/Lid/LidModels.swift`）。

```
open ──(角度 ≤ closeAngle 30° 且 v < −15°/s，或預測：角度 + v·0.1 s ≤ 30° 且角度 ≤ 45°)──► 發出 closed（via .angle）──► closing
closing ──(角度 ≤ closedAngle 5°)──► closed
closing ──(角度 > rearm，且這次闔蓋沒有低於 openAngle)──► open（中途放棄，不出聲）
closing/closed ──(先低於 openAngle，再往上穿越 openAngle 20° 且 v > +10°/s)──► 發出 opened ──► open
closed ──(角度 > rearm 且 v ≥ 0：慢慢打開、或喚醒後第一筆就已經是開的)──► 發出 opened ──► open
open ──(角度 ≤ 5° 持續 1 s，且不是在闔：太慢的闔蓋)──► closed（不出聲，但準備好下一次開蓋）
clamshell 備援：open 時收到「闔上」→ 發出 closed（via .clamshell）；非 open 時收到「打開」→ 發出 opened；和上一次相同的 clamshell 狀態忽略
```

  - rearm = max(45°, closeAngle + 15°, openAngle + 15°)（觸發角度是使用者設定，5…90°）。
  - 同一種轉換 1 s 內只發一次（phase 照常更新）。
  - 開蓋可能還不能播時（dark wake、睡眠中），呼叫端用複本試算、保留原本的偵測器，等之後的讀數或 didWake 再發（`noteClamshell`／`reopen`）。
  - 0°／359.99° 的回繞：闔上的蓋子會讀到 0.00° 或 359.99°。**正規化放在 `LidCoordinator.hingeAngle`（> 270° 視為負角度、夾到 0）**，不在 `LidAngleReport`：解碼器維持 HID descriptor 的 0…360（`slapper-hwcheck lid` 顯示原始值，`LidAngleReportTests` 驗證每個 0.01° 都照原樣解碼），而 App 裡所有用角度的地方（開／闔蓋、creak、拍打 gate、Lid Effects、防盜的開合觸發）都從 las 佇列拿正規化後的讀數。

  闔蓋音效必須在蓋子還在動時就播：實測機的 pmset log 顯示，闔上那一刻螢幕就關、coreaudiod 放掉 assertion，WillSleep 要 5 s 後才來。`SystemPowerMonitor` 的 WillSleep 最多延後 2 s 回覆，讓已經開始的音效播完。開蓋音效要過濾 dark wake（System Capabilities & 0x06、AppleClamshellState、角度 ≥ 8°）。
- `CreakModel`（Lid Creak）：照 LidAngleSensor 的 CreakAudioEngine：|v| < 1°/s 靜音；gain = 1 − smoothstep((|v| − 9.5)/(100.5 − 9.5))（慢推最大聲、快甩幾乎無聲）；rate = 0.80 + 0.30·min(1, |v|/100)；gain 平滑 τ = 50 ms、rate τ = 80 ms。loop 音源是 `creak` 包的 `lid.creak`。

### 5.5 USB 與充電器

- `USBDeviceMonitor`：由 `probe-kit/usb/usb-watch` 移植：一個 `IONotificationPort` 掛在私有佇列；對 `IOUSBHostDevice` 註冊 FirstMatch 與 Terminated，**在同一個佇列上立刻把 iterator 讀完**（這同時是基準清單與啟用通知）；不保留 `io_service_t`，存 entry ID；locationID 缺少時是 nil，不是 0；列舉後延遲補讀介面與 HID usage；定期重新 drain 防止漏掉 terminate。
- `USBBurstCoalescer`：同一個 xHCI bus（`locationID >> 24`，實測機：bus 0 左前、bus 1 左後）450 ms 安靜視窗、最長 2.5 s；1.5 s 內拔了又插（同一個 identity）視為重新列舉，不出聲；billboard 裝置排除。
- `USBRuleEngine`（SlapMac 沒有的功能）：分數 = serial 8 + productID 4 + vendorID 2 + 產品名稱／類別 1；每個有設定的欄位都必須符合。擴充塢（有 hub 或超過 2 個裝置、最佳分數 ≤ 1）視為類別 `.dock`。沒有規則時，若 `playForUnlistedDevices` 就播 USB 包的 `usb.attach`／`usb.detach`。
- **學習模式**：設定頁按「學習下一個裝置」，下一次插入的裝置會產生預填好的規則（`USBIdentity.learnedMatch`：serial 合理就用 serial，否則 VID+PID＋產品名稱）。「最近插入的裝置」清單也能一鍵建立規則。
- 充電器（SlapMac 沒有的功能）：`PowerSourceMonitor`（`notify_register_dispatch(kIOPSNotifyPowerSource)` + `IOPSCopyExternalPowerAdapterDetails`）→ `PowerEdgeDetector` → `ChargerRuleEngine`（瓦數範圍、名稱、family code）。`PowerEdgeDetector` 只看 AC ↔ 電池：第一筆 snapshot 只當基準；**trailing-edge debounce**：狀態改變後要維持 0.3 s、而且和上次回報的不同才回報（`PowerCoordinator` 用一個 settle timer 在 `pendingDeadline` 呼叫 `settle(at:)`），所以 0.3 s 內 AC → 電池 → AC 的瞬斷、或插上又立刻拔掉都不出聲，彈跳的接頭只算一次；事件時間是狀態開始改變的時間（grace 與插線震動規則用它）。不管最後有沒有成為邊緣，每一次原始的 AC 變化都立刻記成插線震動（`arbiter.note`），因為線確實動了。USB-C 充電器不是 data device，通常不會同時觸發 USB 事件；透過擴充塢充電時兩者都會來，由仲裁器去重。

### 5.6 Overlay 與 Combo 閃屏

- 所有 overlay 都是 `NSPanel`（borderless、nonactivating）：`ignoresMouseEvents = true`、透明、無陰影、`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`、`sharingType = .none`（不會被自己的 ScreenCaptureKit 擷取到）。只在效果顯示時存在。
- 閃屏：白色、40 ms 上升、180 ms 淡出；**每秒最多 3 次**（間隔 < 0.34 s 的直接丟掉，不排隊）；不透明度上限 0.6，強度隨 combo 階級增加；開啟「減少動態效果」時改成一次 ≤ 0.15 的淡入淡出。預設關閉，開啟時先顯示光敏性警告。

### 5.7 Anti-Theft、Selfie of Shame、Keep Awake

狀態機（`AntiTheftMachine`，純值型別）：

```
disabled ⇄ idle ──(鎖定且 armOnLock，或「立即開始警戒」)──► arming ──(armingDelay 後)──► armed
armed ──(tamper)──► alarming(level 1)：提高系統音量、警笛、自拍
alarming ──(再被碰，間隔 ≥ 1 s)──► level + 1（最多 4）
alarming ──(最後一次觸發後 maxAlarmSeconds)──► armed（停警笛、還原音量）
arming/armed/alarming ──(解鎖 = Touch ID 或密碼，或 App 內 Touch ID 驗證)──► idle（全部還原）
```

介面用語：idle＝待命中、arming＝倒數中、armed＝警戒中、alarming＝警報中；armingDelay＝「開始前等待」。解除提示音 `alarm.disarmed` 只在 armed／alarming 解除時送出：倒數中就解鎖（從沒進入警戒）不播。

- **武裝**：`ScreenLockMonitor`（distributed notification）→ 等 `armingDelay`（0／5／10／30／60 s，預設 10）→ 換桌布、開始 100 Hz 的 `TamperDetector`、（若設定）闔蓋不睡。武裝後 2 s 內的動靜忽略（穩定期）。arming／armed／alarming 期間持有 `kIOPMAssertPreventUserIdleSystemSleep`（`IdleSleepAssertion`，名稱 `Slapper Anti-Theft armed (prevents idle sleep)`，`pmset -g assertions` 看得到）：螢幕照常變暗關閉，但系統不會閒置睡眠，偵測不會在鎖定 1–2 分鐘後停掉。assertion 屬於行程本身，結束或當掉時由 kernel 釋放，所以不寫 journal、SAFE_MODE 下也照常建立。闔蓋仍會睡眠，除非打開闔蓋不睡。
- **觸發來源**：加速度（重力移除後的線性加速度或傾斜角變化，依防盜專用的靈敏度；`antiTheft.motionTriggers`，「移動電腦時觸發」，預設開）、開合角度變化 ≥ 5°（`lidTriggers`）；選用：拔充電器、USB 變化。四個開關都由 `AntiTheftConfig.accepts` 過濾；設定頁在倒數中、警戒中、警報中不讓使用者改（`AntiTheftUILogic.triggersLocked`），四個都關掉時防盜分頁顯示橘色警告。打開「插拔 USB 裝置時觸發」時，USB 監聽本身也會開（`AppController.usbMonitoringReason`：USB Moaner、Slap Mode 或防盜的 USB 觸發），所以歡迎流程選「防盜」（拍打關閉）時 USB 觸發一樣有效。
- **警笛**：`alarm` 包的 `alarm.siren1…3`（loop），或用語音包最激烈的 clip 循環。等級越高 gain 越大。警笛有自己的音量，**不乘主音量**（主音量 0% 也照樣大聲；系統音量另外由下一項處理）。開始／解除警戒的提示音則**乘主音量**，而且可以關（`antiTheft.playArmCues`，「開始／解除警戒時播提示音」）。
- **解除**：在鎖定畫面解鎖本身就是驗證（Touch ID 或密碼），收到 `screenIsUnlocked` 就解除；在未鎖定狀態下按「解除警戒…」則用 `OwnerAuthenticator`（`LAContext.deviceOwnerAuthentication`）。
- **系統音量**：觸發時記下原本的裝置 UID、音量、靜音（沒有 main element 的裝置另記每個聲道的音量，左右平衡也能還原）→ 寫 journal → 調到 ≥ 0.75 並取消靜音；解除、停止、關閉防盜、結束 App、下次啟動（journal 的擁有者已死）都會還原。journal 一個裝置一筆（`volume`＋新增的 `additionalVolumes`，`RestoreJournal.volumeRecords`）：警報中預設輸出換了（插上耳機、USB 音訊，或原本的裝置被拔掉），下一次升級或裝置變更通知（`OutputDeviceObserver`：`kAudioHardwarePropertyDevices`／`DefaultOutputDevice`，只讀）時新的預設輸出也先寫 journal 再調高。還原時裝置不在（`SystemOutputVolumeError.deviceNotFound` → `VolumeRestoreError.deviceNotFound`）就把那筆留在 journal、記錄 `not connected; kept for later`，裝置接回來時（裝置監聽只在有覆寫或有等待中的紀錄時開著）或下次啟動時再還原。
- **鎖定畫面桌布**：鎖定畫面顯示的是桌布，所以武裝時對**每一個**螢幕設定警報桌布（我們自己畫的「ALARM ACTIVE／請勿移動」，或使用者自訂圖片），原圖逐一以 display UUID 記在 journal；解除時逐一還原（SlapMac 1.4.4 修過第二、三個螢幕沒還原的 bug）。原圖不是可讀的檔案（之後無法設回去）的螢幕不換；解除時原圖檔案已經不在（輪播桌布 App、清掉的下載資料夾），改設系統預設桌布（`/System/Library/CoreServices/DefaultDesktop.heic`），絕不留下警報圖，並以 AppNotice 請使用者重新選擇；連預設桌布都沒有時保留記錄。鎖定後才換的桌布是否會反映在鎖定畫面，還沒有在實機上確認。
- **Selfie of Shame**：觸發時用前鏡頭拍 3 張（間隔 1.5 s），存到 `~/Pictures/Slapper/Intruders/`，可選複製到 iCloud Drive `Slapper/Intruders/`。不錄影、不做人臉辨識。相機權限只在使用者打開這個功能時詢問。設定頁的「測試拍照」（相機允許後才能按，警報中不能按）拍一張存到同一個資料夾並顯示檔名（`SlapperModel.testSelfie`、`selfieTest`）；SAFE_MODE 時不開相機，`SLAPPER_SELFIE_DRY_RUN` 時存一張產生的照片。
- **Keep Awake With Lid Closed（實驗性）**：IOPM assertion 擋不住闔蓋睡眠，只有 `pmset -a disablesleep 1`（root）可以。做法：使用者明確按下開關 → `osascript … with administrator privileges` 以 root 啟動本執行檔的 guard 模式 `--slapper-keepawake-guard <app pid> <fifo> <state> <log>`（`main.swift` 在 sentinel 之後、App 之前呼叫 `KeepAwakeGuard.runIfRequested()`）→ guard 先記錄 state，再執行 `pmset -a disablesleep 1`，然後等 App 結束（kqueue NOTE_EXIT）或 FIFO 收到 release；App 結束、當掉、收到 signal、電量 < 15% 且用電池、過熱（thermalState ≥ serious）時執行 `pmset -a disablesleep 0` 並離開。guard 除此之外不做任何 root 動作；SleepDisabled 原本就是 1（使用者自己設的）時保持原狀。
  - 武裝通常發生在螢幕鎖定之後，管理員密碼視窗在鎖定畫面上沒人能回答，所以 guard 由**開關本身**控制，不跟著武裝（`AntiTheftCoordinator`，不經過狀態機；交給 `AntiTheftController` 的設定一律是 `keepAwakeLidClosed = false`）：防盜模式開著時打開開關 → 一次密碼 → guard 一直維持到關掉開關、關掉防盜模式、結束 Slapper、Slapper 當掉、電量 < 15% 或過熱為止。啟動時絕不提示：上一次留下的開關一律關掉（授權只在這次執行有效），並顯示通知說明。防盜模式關閉時開關不能打開。打開前先寫 journal 的 `keepAwakeActive`；每 10 s 檢查一次 guard，自己結束（低電量、過熱）時開關跟著關掉並顯示通知。
  - 密碼視窗還開著時關掉開關或防盜模式（含「重設所有設定」、結束），會收回密碼視窗（`KeepAwakeGuard.disable()`）；`enable()` 回來後再確認一次，若已不需要就立刻 release，開關維持關閉。release 之後輪詢 `SleepDisabled` 最多 3 s，讀到 0 才清掉 journal 的旗標（原本就是 1 的使用者自設值除外）；仍是 1 時保留旗標並顯示和啟動時相同、帶「還原睡眠設定」動作的通知，不會顯示「已自動關閉」。結束 App 時不等待（guard 看到 App 結束就還原，下次啟動再檢查旗標）。所有 `KeepAwakeGuard` 呼叫都經過 `KeepAwakeBackend`（測試用 fake，絕不出現密碼視窗或執行 pmset）。
  - 重開機或 guard 被殺掉後若 `SleepDisabled` 還是開著，而且 journal 或 guard 的 state 檔說是我們設的（`KeepAwakeGuard.needsRepair`），啟動時顯示「還原睡眠設定」通知與按鈕（按下才要一次密碼），不會自動提權。
  - `SLAPPER_SAFE_MODE`、`SLAPPER_MUTE`、`SLAPPER_SYSTEM_DRY_RUN` 時，App 在呼叫 `KeepAwakeGuard.enable()`／`repairAfterReboot()` **之前**就拒絕並寫記錄；guard 端另有 `SLAPPER_KEEPAWAKE_DRY_RUN`（只模擬 pmset，可以非 root 執行，給 guard 模式的自動檢查用）。

**接線（`Sources/Slapper/Coordinators/AntiTheftCoordinator.swift`，main actor）**

- 啟動順序：先 `recoverStaleJournal`（任何 journal 寫入之前，否則 journal 會變成「自己的」）→ 設定 `KeepAwakeGuard.stateDirectory` 為 journal 所在資料夾 → keep-awake 修復判斷 → 建立 `AntiTheftController` → 啟動 `ScreenLockMonitor`（`SLAPPER_NO_SENSORS` 時不啟動，也不讀真正的鎖定狀態）。啟動時就算螢幕已經鎖定也不會武裝，要等下一次鎖定。
- effectors：警笛 `SirenPlayer`（SoundEngine 的 loop `siren`；`alarm` 包的 `alarm.siren1…3`，或語音包 `slap.punch` 群組最後一個（最激烈的）clip；每級 gain 0.70／0.80／0.90／1.00 × 群組 gain，不乘主音量，`SLAPPER_MUTE` 時只寫記錄）、提示音 `alarm.armed`／`alarm.disarmed`（EventHub，優先序 .alarm，乘主音量；`playArmCues` 關掉時只寫一行 `verdict=off` 記錄）、系統音量 `SystemVolumeAdapter`（`SlapAudio.SystemOutputVolume`＋`OutputDeviceObserver`）、桌布 `WallpaperSwapper`（和啟動時的復原共用同一個）、自拍 `IntruderCamera`（每次觸發一個 detached task，解除時取消：拍完當前這張就停並關相機）、tamper 監看 `TamperPipeline`、閒置睡眠 `IdleSleepAssertion`。防盜開著時，警笛與提示音的檔案會預先解碼（`EventSoundDemand`；提示音關掉時不解碼）。
- 觸發：`TamperPipeline` 在加速度計佇列（樣本）與 las 佇列（角度）共用一把鎖餵同一個 `TamperDetector`，只在 `monitorTamper(true)` 之後才算；回報的原因 hop 到 main 再交給 controller。**警笛響的時候，線性加速度門檻 ×3**（傾斜與開合不變）：喇叭會震動機身，警笛如果自己觸發自己，`maxAlarmSeconds`（從最後一次觸發起算）就永遠不會到。USB burst 與拔充電器從 EventHub 交過來，只在 armed／alarming 時轉給 controller（controller 與狀態機再依開關過濾）。
- phase 改變：更新 `model.live`、`EventArbiter.setAlarmActive`（警報獨佔），警報開始時取消等待中的播報員台詞與 combo 閃屏，並讓 EnergyPolicy 重新計算（armed／alarming 時加速度計至少 100 Hz、las 開著給開合觸發）。
- 解除：鎖定畫面解鎖即解除；未鎖定時「解除警戒…」用 `OwnerAuthenticator`（`SLAPPER_SAFE_MODE` 時在呼叫之前就拒絕，不顯示任何系統視窗）。武裝中要關掉防盜模式時，UI 先要求 Touch ID／密碼；「重設所有設定」與歡迎流程在武裝中或警報中（`SlapperModel.antiTheftProtecting`）不會改動防盜設定、也不會關掉防盜。
- 結束（`applicationWillTerminate`，SIGTERM／SIGINT／SIGHUP 也會走到）：警笛 → 系統音量 → 桌布 → tamper 監看（`AntiTheftController.shutdown`，同步）→ keep-awake guard（release）→ overlay → 蓋子／USB／電源監聽 → 加速度計同步還原。
- `SLAPPER_SYSTEM_DRY_RUN=1`（自動檢查）：`AntiTheftController.dryRun` 把音量、桌布換成模擬裝置（journal 旁的 `dry-run-volume.json`、`dry-run-desktop.json`；裝置 ID 都以 `slapper-dry-run` 開頭），keep-awake 永遠不模擬，自拍只在相機本身也是 dry run（`SLAPPER_SELFIE_DRY_RUN`）時才拍。journal 的寫入與還原和正式版完全一樣，模擬裝置還會**拒絕任何 journal 裡還沒有原值的變更**，所以 dry run 能證明「先寫 journal 再改」。被 `kill -9` 之後，下一次 dry-run 啟動用同樣的模擬裝置復原。正式啟動遇到 dry run 留下的 journal 會直接丟掉（沒有真正的東西要還原）；dry run 遇到有真正記錄的 journal 則完全不碰。

### 5.8 Vehicle Motion Cues

`MotionCueModel`：重力基準（Recenter 時取最近 1 s 平均）→ 線性加速度（裝置座標）→ τ = 100 ms 追隨 → × 靈敏度倍率（Gentle 1.0、Balanced 1.7、Responsive 3.0）→ 點的流動：加速往下流、煞車往上流、轉彎往側邊流（水平、垂直各有反向開關）。左右各 N 顆（預設 8）點，落在距螢幕邊 1.2%–15% 寬（乘 spread）的窄帶內，垂直 3.5%–96.5%，接近帶邊時淡出。`MotionCuesOverlay` 在內建螢幕兩側畫兩條點擊穿透的窄帶視窗：Lava（暖色熔岩光球）、Ice（冷藍冰晶）、Beacon（朝運動方向旋轉的光束透鏡）、Simple（依背景亮度選黑或白，需要螢幕錄製權限，以 ≤ 4 fps 取樣）。外觀全部是我們自己畫的。NSView displayLink 驅動，靜止時降到 0 fps；尊重「減少動態效果」。

接線（`VisualCoordinator`，main actor）：加速度計佇列上的 `MotionSampleTap` 把樣本平均成固定 1/60 s 格子的平均值，一次一個 main hop 成批交給 `MotionCueModel.ingest`；overlay 每次 refresh 在 `frameProvider` 裡 step 一次 model，收到要求移動的樣本時 `wake()`。只在 `EnergyPolicy.motionCuesActive`（開著、未鎖定、沒睡眠、沒闔蓋、不是低電量模式——除非打開 `motionCues.runInLowPowerMode`「低耗電模式時照常運作」）而且 overlay 找得到可用的內建螢幕時執行；闔蓋只用外接螢幕時不顯示（和 SlapMac 一樣）。`SLAPPER_MOTIONCUES_DRY_RUN=1` 時畫在離屏的 CALayer（`MotionCuesOverlay.dryRun`），不開視窗、不擷取。

### 5.9 Lid Effects（Drift／Dusk／Mist）

`LidEffectModel`：p = clamp((engageAngle − 角度)/(engageAngle − 3°))，m = smoothstep(p)，i 以 τ ≈ 190 ms 追隨 m；tilt = i·maxTilt（perspective 1400 px、以底邊為軸 rotateX）、上緣羽化 0 → 22%·i、三層遮罩模糊（0.7%／1.8%／3.8% 螢幕寬）整體不透明度 min(1, i·blurStrength)、角落與頂部陰影 i·maxShade。三種樣式的起始參數取自 slapmac.com 的公開 demo（Drift 0.85／0.45／72°、Dusk 0.70／0.95／78°、Mist 1.30／0.50／68°），Custom 模式再乘使用者的 tilt／blur／shade 倍率。`engageAngle` 預設 90°（官網 demo 假設全開 130°，但一般使用角度 100–120° 時會一直有些微傾斜，所以改成從 90° 開始）。

`LidEffectsOverlay`：只有在 `LidEffectModel.isVisible` 時才用 ScreenCaptureKit 擷取內建螢幕（排除自己的視窗），用 IOSurface／Metal 的 CIContext 做模糊，畫在 `.screenSaver` 等級的 overlay 上；每一幀處理完就丟，不寫入磁碟。蓋子打開超過 engageAngle、螢幕睡眠、Motion Cues 開著時停止擷取。設定頁的預覽卡用靜態快照與拖曳滑桿（「跟著我的蓋子」開關、「▶ 播放預覽」）。

接線（`VisualCoordinator`）：las 佇列把每筆正規化後的讀數放進 `LidAngleMailbox`；main 上只有在蓋子低於 engageAngle + 5°（或摺疊還看得見）時才跑 60 Hz 的 render timer（`LidEffectModel.update` → `overlay.render`），其他時候由 10 Hz 的開合更新重新啟動它。蓋子停在只摺一點點的角度（1.5 s 內變化 ≤ 1°，目標 m < 0.1，預設 engage 90° 時約 73° 以上）時 `LidEffectModel.isResting`：摺疊淡出、overlay 與擷取停止、timer 停掉，直到角度再變化超過 1°（`wouldWake`），所以用 80–89° 使用電腦時不會一直開著 30 fps 的擷取。低電量模式時暫停，除非打開 `lidEffects.runInLowPowerMode`。只在 `EnergyPolicy.lidEffectsActive` 而且 `ScreenCaptureAccess.isGranted`（preflight，不會跳提示）時 `prepare()`；否則 `tearDown()`。Motion Cues 開著時寫 `lid effects paused (motion cues)`。螢幕錄製的提示只來自使用者按「允許螢幕錄製…」。`SLAPPER_LIDFX_DRY_RUN=1` 時用 `LidEffectsOverlay.dryRun()`（合成桌面、真實的 Core Image 管線，不開視窗、不用 ScreenCaptureKit）。

### 5.10 選單列與 UI

- 選單列：手掌圖示＋文字（`menuBarDisplay`：拍打次數「✋ 400」／即時角度「✋ 104°」／只有圖示）。只在選單列，沒有 Dock 圖示（LSUIElement）。
- 選單面板：分成聲音（拍打模式、USB 插拔音效、蓋子吱嘎聲、開蓋／闔蓋音效、充電器音效）、防盜（防盜模式）、畫面（暈車輔助、畫面效果）三組，每列一個開關和一個 › 設定連結；下面是主音量、拍打次數、測試音效、設定、結束。
- 設定視窗分頁：一般、拍打、音效包、USB、蓋子、充電器、防盜、暈車輔助、畫面效果、關於。每個模式分頁第一個是主開關，關著時只顯示它和一句說明；少用的選項收在「進階」。
- Onboarding（第一次啟動，或從「設定 › 一般」重新開啟）：歡迎 → 音量與光敏性提醒 → 用途（拍打／防盜／兩者都要）→ 拍打測試（偵測到 1 次就通過，可略過）→ 完成。權限一律延後到用到時再問。

---

## 6. 設定 v2 schema 與遷移

型別定義在 `Sources/SlapCore/ContractsV2/Settings.swift`，編解碼在 `Sources/SlapCore/Settings/SettingsCodecV2.swift`。

- 存在 UserDefaults 的 `settings.v2`（一份 JSON）。lifetime 拍打次數存在 `slapCount`，不在設定裡，所以「重設所有設定」預設保留它。
- **寬鬆解碼**：把存的 JSON 深度合併到 `SlapperSettings()` 的 JSON 上（物件逐鍵合併、未知鍵丟掉、陣列整個取代），再解碼；失敗時逐個葉節點嘗試，解不出來的葉節點保留預設，陣列裡壞掉的元素個別丟掉。規則型別（`USBDeviceRule`、`ChargerRule`）的元素本身也寬鬆解碼。最後 `sanitized()` 把數值夾回範圍。
- **遷移**：第一次啟動 v2 時，如果沒有 `settings.v2` 但有 `settings.v1`，用第一版的 `SettingsCodec` 解出 `AppSettings` 再 `SettingsMigration.migrate`。`settings.v1` 保留不動，所以退回舊版仍然能用。

| v1 欄位 | v2 欄位 | 規則 |
|---|---|---|
| `enabled` | `slap.enabled` | 照搬 |
| `sensitivity`（5 個 preset） | `slap.sensitivity` | `preset.sliderPosition`（0／0.25／0.5／0.75／1） |
| `masterVolume` | `general.masterVolume` | 照搬 |
| `cooldown` | `slap.cooldown` | 夾到 0.1–3.0 |
| `packID` | `slap.packID` | `"default"`（第一版的預設包）→ `PackFormat.defaultSlapPackID`（`whiny`），其他照搬 |
| `reportIntervalUS` | `advanced.reportIntervalUS` | 照搬 |
| — | `general.onboardingCompletedVersion = 1`、`onboardingIntent = .slap` | 舊使用者不再看到 onboarding |

| 區塊 | 主要欄位（預設） |
|---|---|
| `general` | `masterVolume 0.8`、`dynamicVolume true`、`menuBarDisplay .slapCount`、`onboardingCompletedVersion 0`、`onboardingIntent nil`、`acknowledgedPackWarnings []` |
| `slap` | `enabled true`、`sensitivity 0.25`、`cooldown 1.0`、`packID "whiny"`、`playModeOverride nil`、`comboAnnouncer true`、`comboFlash false`、`comboFlashStrength 0.6` |
| `packs` | `overrides [packID: {gain, playMode}]`、`hiddenPackIDs []` |
| `usb` | `enabled false`、`packID "usb"`、`followSlapPack true`、`useVoiceClips true`、`playForUnlistedDevices true`、`playOnAttach true`、`playOnDetach true`、`volume 1`、`rules []` |
| `lid` | `creakEnabled false`、`creakPackID "creak"`、`creakVolume 0.9`、`openCloseEnabled false`、`openSound .pack("lid","lid.open")`、`closeSound .pack("lid","lid.close")`、`closeTriggerAngle 30`、`openTriggerAngle 20`、`duckCreakDuringOpenClose true` |
| `lidEffects` | `enabled false`、`style .drift`、`customization .defaults`、`custom {tilt 1, blur 1, shade 1}`、`engageAngle 90`、`runInLowPowerMode false` |
| `power` | `enabled false`、`connectSound .pack("usb","power.connect")`、`disconnectSound .pack("usb","power.disconnect")`、`volume 1`、`chargerRules []` |
| `antiTheft` | `enabled false`、`armOnLock true`、`armingDelay 10`、`sensitivity 0.5`、`motionTriggers true`、`lidTriggers true`、`powerUnplugTriggers false`、`usbTriggers false`、`siren .siren1`、`sirenPackID "alarm"`、`sirenVoicePackID "whiny"`、`overrideSystemVolume true`、`playArmCues true`、`escalateOnTouch true`、`maxAlarmSeconds 120`、`swapWallpaper true`、`customWallpaperPath nil`、`selfieEnabled false`、`selfieCount 3`、`selfieInterval 1.5`、`copySelfiesToICloud false`、`keepAwakeLidClosed false` |
| `motionCues` | `enabled false`、`look .lava`、`size 42`、`spread 0.5`、`visibility 0.8`、`dotsPerSide 8`、`sensitivity .balanced`、`reverseHorizontal false`、`reverseVertical false`、`runInLowPowerMode false` |
| `advanced` | `reportIntervalUS 1250`、`detectorEngine .jerk`、`typingGuard true`、`lidMotionGuard true`、`plugImpactSuppression 1.5`、`impactLookahead 0`、`arbiterWindow 1.5`、`audioIdleSuspendOnBattery 30`、`audioIdleSuspendOnAC 300` |

**後來新增的 4 個欄位**（為了讓每個功能都能單獨開關；`schemaVersion` 不變，沒有這些鍵的舊文件經深度合併後都是 `true`，所以既有使用者的行為不變）：

| 欄位 | 介面 | 接線 |
|---|---|---|
| `antiTheft.playArmCues` | 防盜 › 警報 › 「開始／解除警戒時播提示音」 | `EventHub.alarmCueNow`：關掉時寫一行記錄就返回；開著時音量 = 主音量（警笛不變）。`EventSoundDemand` 關掉時不預先解碼提示音。 |
| `antiTheft.motionTriggers` | 防盜 › 進階 › 觸發方式 › 「移動電腦時觸發」 | `AntiTheftConfig.motionTriggers`（由 `init(settings:)` 帶入），`accepts(.motion)` 回傳它；開闔蓋子、充電器、USB 觸發不受影響。 |
| `usb.playOnAttach` | USB › 聲音 › 「插入時出聲」 | `EventHub.routeUSB`：在 `guard s.enabled` 之後，這個方向關著就 `arbiter.note`（插線震動照樣記下）並以 `verdict=off (USB attach/detach sound off)` 結束；依裝置的規則也一樣。最近插入的裝置、學習模式照常。`EventSoundDemand` 跳過這個方向。防盜的 USB 觸發不受影響。 |
| `usb.playOnDetach` | USB › 聲音 › 「拔除時出聲」 | 同上，拔除方向。 |

提示音跟著主音量，而且只有真的警戒過（armed／alarming）才播解除提示音。

各欄位的合法範圍寫在 `SlapperSettings.sanitized()` 的說明裡。新增欄位不需要改版本號（舊文件只是缺少該欄位）；改名或移除欄位才要提高 `schemaVersion` 並加遷移步驟。

---

## 7. 音效包格式 v2

一個資料夾＝一個包：`manifest.json`＋音檔（＋選用的 `CREDITS.md`）。v2 **只新增選用欄位**，所以：每個 v1 manifest 都是合法的 v2 manifest；v2 manifest 放到第一版也能載入（JSONDecoder 忽略未知鍵）。

### 7.1 欄位

| 層級 | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 包 | `id`、`name`、`groups` | v1 | 必填 |
| 包 | `formatVersion` | Int | 2＝刻意使用 v2 欄位；不影響解碼 |
| 包 | `description`、`symbol` | String | 選擇器裡的一句說明、SF Symbol 或 emoji |
| 包 | `category` | `voice`／`effect`／`event`／`combo`／`alarm`／`custom` | 沒寫時由內容推論（`PackSummary.category`） |
| 包 | `playMode` | `random`／`tiered`／`forceOrdered`／`escalation`／`combo` | 沒寫時 `PlayMode.inferred`：有 `combo.*` → combo；有 `slap.tap/slap/punch` → tiered；否則 random |
| 包 | `escalation` | `{halfLife 30, resetAfter 300, levels?, scale?}` | 缺的鍵用預設 |
| 包 | `combo` | `{chainWindow 2, tierThresholds [2…9], heavyFromTier 8, ko "chainEnd", koMinTier 8, announcerDelay 0.2, announcerGain 0.7, flash true}` | 缺的鍵用預設 |
| 包 | `contentWarning`、`credits` | String | 第一次選用前顯示警告；授權檔的相對路徑 |
| 群組 | `files`、`gain`、`rateJitter` | v1 | `files` 依「最溫和 → 最激烈」排列 |
| 群組 | `loop` | Bool | 無縫循環；沒寫時 `lid.creak`、`alarm.siren*` 視為 loop |

事件鍵：`slap`（全部 clip，溫和 → 激烈）、`slap.tap`／`slap.slap`／`slap.punch`、`combo.hit.light|medium|heavy`、`combo.tier1…8`、`combo.ko`、`lid.creak`、`lid.open`、`lid.close`、`usb.attach`、`usb.detach`、`power.connect`、`power.disconnect`、`alarm.siren1…3`、`alarm.armed`、`alarm.disarmed`。查找沿前綴退回（`slap.punch` → `slap`）。

### 7.2 排序語意與播放模式

- `files` 的順序只在 `forceOrdered` 與 `escalation` 有意義；`random`、`tiered` 用 shuffle bag（不立即重複）。
- `random`：在 `slap` 群組隨機。
- `tiered`：力道等級挑 `slap.tap`／`slap.slap`／`slap.punch`，缺的退回 `slap`。
- `forceOrdered`：index = round(intensity·(N−1)) ± 1 隨機。輕拍溫和、重擊激烈。
- `escalation`：見 7.3。
- `combo`：見 7.4；沒有 `combo.*` 的包退回 tiered。
- 使用者可以在設定裡覆寫任何包的播放模式（`slap.playModeOverride` 或 `packs.overrides[id].playMode`）。

### 7.3 Escalation（連拍升級）

每次被接受的拍打：score = score·0.5^(Δt/halfLife) + 1；超過 `resetAfter` 沒拍就從 1 重來。level = min(⌊N·(1 − e^(−(score−1)/scale))⌋, N−1)，scale = (ssMax − 1)/ln(N+1)，ssMax = 1/(1 − 0.5^(cooldown/halfLife))（spank 的公式：以最快頻率持續拍才會到最後一檔）。例：cooldown 1 s、N = 60 → ssMax ≈ 43.8、scale ≈ 10.4。`levels` 小於 clip 數時，把排好的清單切成 `levels` 段，在段內隨機。內建的 `scream` 包預設用這個模式。

### 7.4 Combo

- 連擊數：與上一下的間隔 ≤ `chainWindow`（2 s）就 +1，否則重新從 1 開始。
- 每一下播 `combo.hit.light|medium|heavy`（依力道）；到了 `heavyFromTier` 之後每一下都是 heavy（「最高連段改用重拳」）。
- 連擊數第一次達到 `tierThresholds[k−1]` 時，在 +`announcerDelay` 播 `combo.tier<k>`（音量 = `announcerGain` × 群組 gain × packGain × 主音量，不隨力道變化），播報員可關（`slap.comboAnnouncer`）。
- 播報員一次只說一句（`AnnouncerQueue`，在 `SlapPipeline` 裡）：上一句還在播時新台詞等它播完；還在等的台詞被更新的階級取代（`cancelDelayed(.announcer)`），K.O. 也走同一個佇列。
- 連段結束的判定用 `SlapPlanner.chainClock`（樣本時間 − 偵測器的 peak hold），因為拍打以觸發時間計數、卻要 peak hold 之後才發出；計時器另外多留 0.1 s。關閉 Slap Mode 時連段直接結束（不播 K.O.），等待中的台詞取消。
- K.O.：`chainEnd`＝連段結束（2 s 沒拍）時若曾達到 `koMinTier` 就播 `combo.ko`；`maxTier`＝超過最後一階的那一下就播並重新開始；`none`＝不播。
- 閃屏：每一下送出 `FlashIntent`（強度隨階級增加），實際顯示受使用者設定與光敏性限制（§5.6）。

---

## 8. 自訂音效匯入

1. 使用者把**資料夾或音檔**拖到「音效包」分頁（或用「匯入…」按鈕）。
2. `PackImportPlanner.plan`（純邏輯）：
   - 有 `manifest.json` 的資料夾 → 當成一個包匯入，保留它的 v2 欄位，檔名改成轉檔後的 `.caf`。
   - 沒有 manifest 的資料夾或散檔 → 依**檔名前綴慣例**分群：去掉結尾編號（`_03`、`-3`、` (3)`）→ `-`／`_` 換成 `.` → 如果是已知事件鍵或其前綴就放進那一群（`slap-punch_03.wav` → `slap.punch`、`usb_attach.mp3` → `usb.attach`）；別名：`tap/slap/punch/hit` → `slap.*`、`open/close` → `lid.*`、`plug/unplug` → `usb.*`、`charger-in/charger-out` → `power.*`；其他一律進 `slap`。群組內依檔名的自然排序，就是強度順序。
   - 支援 wav、aif/aiff、caf、m4a（AAC/ALAC）、mp3、flac、ogg/opus（MP4 裡的 Opus 不支援）。超過 200 個檔或單檔 50 MB 會被略過並說明原因。
   - 包 ID 是 `custom-<名稱 slug>`，和既有 ID 重複時加 `-2`、`-3`，永遠不會遮住內建包。
3. `PackImporter.perform`（SlapAudio，背景執行）：解碼 → 去掉頭尾 −45 dBFS 以下的靜音（保留 5 ms）→ 5 ms／10 ms 淡入淡出 → 響度正規化到 −16 dBFS（gated RMS），峰值不超過 −1 dBFS（只縮放，不壓縮、不削波）→ 超過 15 s 截斷 → 寫成 48 kHz 16-bit CAF → 寫 `manifest.json`（formatVersion 2、category custom）→ 用 `SoundPack(directory:)` 重新驗證。先寫到 `<id>.importing`，成功才改名，所以中途失敗不會留下半個包。loop 群組不截斷也不淡入淡出。
4. 存放位置：`~/Library/Application Support/Slapper/Packs/<id>/`。內建包（App 內）唯讀；匯入的包可以在 UI 刪除（移到垃圾桶，不是永久刪除）。
5. 匯入的包和內建包一樣出現在每個模式的選擇器裡；USB 規則、開／闔蓋、充電器等 slot 也可以指定匯入包裡的單一檔案（`SoundRef.file`）。

沒有做麥克風錄音：檔案匯入已經涵蓋自訂音效，錄音需要麥克風權限，而且不能碰共用引擎的 `inputNode`。

---

## 9. 各模式的音效包選擇與解析

設定裡的每個聲音 slot 都是一個 `SoundRef`：

| 值 | 意思 |
|---|---|
| `.none` | 不出聲 |
| `.packDefault` | 該模式選的包＋這個 slot 的預設事件鍵 |
| `.pack(id, key)` | 指定包；`key` 為 nil 時用 slot 的預設鍵 |
| `.file(packID, file)` | 指定包裡的一個檔案（通常是匯入的自訂包） |

`SoundResolver` 的查找順序：

1. 指定的包，沿 `fallbackKeys`：先是前綴鏈（`usb.attach` → `usb`）；若允許語音退回（USB 的 `useVoiceClips`），再試語音 clip：`usb.attach`／`lid.open`／`power.connect` → `slap.slap`、`slap`；`usb.detach`／`lid.close`／`power.disconnect` → `slap.tap`、`slap`；`alarm.*` → `slap.punch`、`slap`。
2. 依序查內建事件包 `usb`、`lid`、`creak`、`combo`、`alarm`（只走前綴鏈，不退回語音）。例如充電器音效其實放在 `usb` 包裡，選了別的包也找得到。
3. 都找不到就不出聲並寫記錄，不會當掉。

各模式預設的包：Slap → `whiny`；Combo → `combo`（播放模式自動是 combo）；USB → **跟著拍打音效包**（`usb.followSlapPack`，預設開；關掉時用 `usb.packID`，預設 `usb` 提示音包）；Lid Creak → `creak`；開／闔蓋 → `lid`；充電器 → `usb`（`power.*`）；防盜警笛 → `alarm`。

USB Moaner 的模式包是 `SlapperSettings.usbModePackID`：`followSlapPack` 開著時就是 `slap.packID`，所以預設插入播 `whiny` 的 `slap.slap`、拔除播 `slap.tap`（語音退回）；依裝置規則裡的 `.packDefault` 也跟著它，指定了包的規則不受影響。`followSlapPack` 是新增欄位：沒有這個鍵的舊設定，如果 `usb.packID` 還是 `usb`（從沒改過）就視為開，改過別的包就視為關，保留原本的選擇（`SettingsCodecV2.applyAddedFieldDefaults`）。

---

## 10. 權限與 TCC 流程

| 功能 | 權限 | 何時詢問 | 拒絕時 |
|---|---|---|---|
| 加速度計、開合角度、USB、電源、鎖定偵測 | 不需要（實測：無 root、無提示） | — | — |
| 登入時自動打開 | 登入項目（SMAppService） | 使用者切換開關 | 顯示「等待允許」與打開系統設定的按鈕 |
| Lid Effects、Motion Cues「Simple」 | 螢幕錄製 | 使用者打開這兩個功能時按「允許螢幕錄製」→ `CGRequestScreenCaptureAccess()` | 功能維持關閉，顯示打開系統設定的按鈕；授權後需重新啟動 App |
| Selfie of Shame | 相機（Info.plist 的 `NSCameraUsageDescription`） | 使用者打開「入侵者自拍」或按測試按鈕 | 防盜照常運作，只是不拍照 |
| Keep Awake With Lid Closed | 管理員密碼 | 使用者打開開關時（一次，授權只在這次執行有效；見 §5.7） | 防盜照常運作，闔蓋會睡眠 |
| App 內解除防盜 | Touch ID／密碼（LocalAuthentication，不是 TCC） | 按「解除警戒…」 | 保持武裝 |

- 一律用 `open`（`make run`）啟動 .app，TCC 才會算在 Slapper 頭上；固定的 designated requirement 讓重新編譯後授權仍有效。
- 永遠不碰 `AVAudioEngine.inputNode`（會觸發麥克風指示燈與權限提示）。
- macOS 15 起，螢幕錄製授權會定期請使用者再確認；這是系統行為，UI 要能清楚顯示「需要重新允許」。

---

## 11. 安全規則

1. **加速度計**：只寫 accel driver 的 3 個 key；喚醒前必有 sentinel；用 owner marker 處理孤兒；結束時同步還原；看門狗負責中斷後重新喚醒。需要與否只由 §5.1 決定，沒有其他寫入路徑。
2. **開合角度感測器只讀**：只能 `IOHIDDeviceOpen(kIOHIDOptionsTypeNone)`、`GetReport`、input report callback；不能寫 registry 屬性、不能送 output／feature report、不能 Seize、不能碰 accel／gyro／als driver。`Tests/SlapHardwareTests/ReadOnlyGuardTests.swift` 會掃描原始碼擋下違規。
3. **USB 與電源只讀**：只讀 registry、只收通知；不開 USB user client。WillSleep／CanSystemSleep 一定回覆（最多延後 2 s）。
4. **系統狀態變更一律先記錄、一定還原**（`RestoreJournal`，`~/Library/Application Support/Slapper/restore-journal.json`）：警報音量（每個輸出裝置一筆）、每個螢幕的桌布、闔蓋不睡。還原時機：解除、關閉功能、`applicationWillTerminate`（含 SIGTERM／SIGINT／SIGHUP）、下次啟動（journal 擁有者已死）。當時不在的輸出裝置與螢幕留在 journal，接回來時或下次啟動時還原。Keep Awake 另外由 root guard 在 App 結束或當掉時還原，journal 的旗標要讀到 `SleepDisabled` = 0 才清掉。
5. **警報音量**：只在警報中改，最低 0.75、不超過 1；不是警報就絕不改系統音量。警報中換了預設輸出，新的裝置也先記錄再調高。`maxAlarmSeconds` 後自動停。
6. **閃屏**：預設關閉；開啟前顯示光敏性警告；每秒最多 3 次、不透明度上限 0.6、只有白色；尊重「減少動態效果」。
7. **相機**：只在「武裝中且被觸發」時開啟，拍完就關；照片只存在本機（與使用者選擇的 iCloud Drive）。
8. **沒有網路、沒有遙測**：不連網、不做匿名診斷、不做自動更新。
9. **自動化檢查的保護**：`SLAPPER_MUTE=1` 讓所有輸出（含 loop、警笛）位元級靜音，並且不改系統音量；`SLAPPER_SAFE_MODE=1` 讓所有系統狀態變更（音量、桌布、闔蓋不睡、相機）變成只寫記錄的 no-op，Touch ID、相機、管理員密碼與螢幕錄製的提示都在呼叫之前就拒絕，並且隱含 `SLAPPER_FLASH_DRY_RUN`、`SLAPPER_MOTIONCUES_DRY_RUN`、`SLAPPER_LIDFX_DRY_RUN`（check bundle 和使用者的版本共用 bundle ID 與螢幕錄製授權，所以只開 SAFE 的檢查打開畫面效果也不會開視窗或啟動 ScreenCaptureKit）；`SLAPPER_SYSTEM_DRY_RUN=1` 讓防盜在模擬裝置上完整跑一次 journal 流程（§5.7）；`SLAPPER_MOTIONCUES_DRY_RUN`／`SLAPPER_LIDFX_DRY_RUN` 讓 overlay 只畫在離屏；`SLAPPER_SELFIE_DRY_RUN` 讓相機改用產生的圖片。
10. **原始感測器資料不寫入記錄、不上傳**（包括開合角度與 Motion Cues）。

---

## 12. 能源政策

`EnergyPolicy` 是純函式，App 在任何相關變化時重新計算，然後交給加速度計服務的 start／stop／setInterval：

| 資源 | 開啟條件 | 速率 |
|---|---|---|
| 加速度計 | Slap Mode、拍打測試、防盜武裝、Motion Cues | 800 Hz（Slap）／100 Hz（其他；防盜在鎖定畫面武裝時 Slap 偵測器暫停，只有 100 Hz） |
| 開合角度 | Creak、開／闔蓋音效、選單列顯示角度、Lid Effects、防盜的開合觸發、拍打的開合 gate | 靜止 10 Hz；移動中、< 70°、或 creak／Lid Effects 時 30 Hz；低電量模式最多 10 Hz（creak／Lid Effects 除外） |
| USB、電源、鎖定 | 對應功能開啟時（USB：USB Moaner、Slap Mode 的插線震動防護、防盜的 USB 觸發） | 事件驅動，閒置零成本 |
| 音訊引擎 | 有聲音要播時 | 用電池時閒置 30 s 暫停，插電時 300 s |
| Overlay | 效果顯示時才有視窗 | Motion Cues 靜止時 0 fps；Lid Effects 只在闔蓋過程擷取 |

- 睡眠時加速度計關閉（看門狗在喚醒後重新啟動）；闔蓋且會睡眠時 Slap 不需要感測器（防盜武裝中只開防盜的 100 Hz）。
- 低電量模式：Lid Effects 與 Motion Cues 暫停並顯示提示；兩者各有「低耗電模式時照常運作」開關（`motionCues.runInLowPowerMode`、`lidEffects.runInLowPowerMode`，預設關）可以選擇仍要使用。
- 防盜武裝中持有防止閒置睡眠的 assertion（§5.7），所以武裝時比較耗電；UI 有說明。
- 加速度計的主要成本在 WindowServer（800 Hz 時多約 2.4% CPU），所以只有 Slap 需要時才用 800 Hz。

---

## 13. 執行緒模型

| 佇列／actor | 擁有者 | 做什麼 |
|---|---|---|
| main actor | App | `SlapperModel`、UI、overlay 視窗（SlapVisual）、`ScreenLockMonitor`、`WallpaperSwapper`、`AntiTheftController`、`AntiTheftCoordinator`、`VisualCoordinator`、`LoginItemController` |
| 加速度計佇列（`AccelerometerService.queue`） | SlapHardware | 樣本 → `SlapPipeline`：先分送給 `TamperPipeline`（鎖）與 `MotionSampleTap`（1/60 s 平均、成批 hop 到 main），再給拍打偵測（只在 Slap Mode 或拍打測試需要時）、gate、cooldown、`SlapPlanner`、播放 |
| `slapper.events`（EventHub） | App | 非拍打事件的路由、仲裁、`SoundResolver`、送出播放 |
| las 佇列（`LidAngleService.queue`） | SlapHardware | 輪詢、回繞正規化、`LidMotionEstimator`、`LidOpenCloseDetector`、`CreakModel`（→ `updateLoop`）、`TamperPipeline.ingestLid`、角度送到 main（≤ 10 Hz）與 `LidAngleMailbox`（Lid Effects 的 60 Hz render） |
| USB 佇列（`USBDeviceMonitor.queue`） | SlapHardware | 通知、補讀、`USBBurstCoalescer` 的 `DispatchSourceTimer` |
| 電源佇列 | SlapHardware | `SystemPowerMonitor`、`PowerSourceMonitor`、WillSleep 延後回覆 |
| 音訊佇列（`slapper.audio`） | SlapAudio | 引擎、聲部、loop ramp、延遲播放 |
| ScreenCaptureKit 佇列 | SlapVisual | 擷取幀 → CIContext → 交給 main 上的 layer |
| 相機 session 佇列 | SlapSecurity | AVCapture |

規則：
- 熱路徑（加速度計佇列）不拿 main 的任何東西、不等待；結果用 `onMainAsync` 丟回 main。
- 跨佇列共用的狀態只有：`EventArbiter`（lock）、`SoundEngine`（自己是 thread-safe）、各 mailbox（最新值覆蓋，`OSAllocatedUnfairLock`）、`TamperPipeline`（加速度計與 las 兩個佇列共用的 `TamperDetector`，lock）。
- 從 main 改設定一律非同步 post 到各佇列（`SlapPipeline.apply`），不同步等待。
- 所有計時器用 `DispatchSourceTimer` 並給明確的小 leeway（本機實測 `asyncAfter` 長延遲會晚約 5%）。

---

## 14. 測試策略與無聲的實機檢查

- **單元測試**（`make test HERMETIC=1`，不出聲、不碰硬體）：SlapCore 的所有純邏輯（固定時鐘、固定 seed）；SlapAudio 用 offline manual rendering；SlapHardware 測解碼與屬性字典解析，外加只讀規則的靜態掃描；SlapSecurity／SlapVisual 測純函式與 fake。
- **契約測試**：`Tests/*/…ContractTests.swift` 以「從不執行的 closure」引用每個 v2 API 的簽章。改簽章會讓它編譯失敗，提醒你檢查所有使用者。
- **opt-in 實機測試**：`SLAPHW_LIVE=1` 才執行的只讀測試（las 讀一次、列出 USB 裝置、讀電源狀態）；`SLAPAUDIO_LIVE=1 SLAPPER_MUTE=1`。
- **App 無聲檢查**：`make run-muted AUTOQUIT=<秒> LOG_DIR=<資料夾>`，加上：

| 環境變數 | 用途 |
|---|---|
| `SLAPPER_MUTE=1` | 全部靜音，v2 也擋掉系統音量變更 |
| `SLAPPER_SAFE_MODE=1` | 不改任何系統狀態（音量、桌布、闔蓋不睡、相機），並隱含三個 overlay dry run（閃屏、Motion Cues、Lid Effects） |
| `SLAPPER_DEBUG_EVENTS` | 例：`impact=0.8@3,usb.attach:0781:5581@5,lid.close@7,power.connect:96@9,lock@11,tamper@14,unlock@16`；事件走和硬體相同的路徑（拍打略過偵測與 gate，但不略過 cooldown 與仲裁），檢查記錄檔裡的決策行 |
| `SLAPPER_SKIP_ONBOARDING=1` | 自動化時跳過歡迎流程（不寫入設定） |
| `SLAPPER_DEFAULTS_SUITE` | 設定與拍打次數改存在這個 UserDefaults suite，自動化檢查不碰使用者真正的設定 |
| `SLAPPER_NO_SENSORS=1` | 不啟動任何感測器與硬體監聽（加速度計、las、USB、電源），注入的事件照常處理 |
| `SLAPPER_PACKS_DIR` | 開發用音效包資料夾 |
| `SLAPPER_LOG_DIR`、`SLAPPER_AUTOQUIT_SECONDS` | 記錄檔資料夾、N 秒後自動結束 |
| `SLAPPER_SYSTEM_DRY_RUN=1` | 防盜的音量、桌布改用 journal 旁的模擬裝置，journal 照常寫入、還原（§5.7） |
| `SLAPPER_MOTIONCUES_DRY_RUN=1`、`SLAPPER_LIDFX_DRY_RUN=1` | overlay 畫在離屏，不開視窗、不擷取、不檢查螢幕錄製 |
| `SLAPPER_SELFIE_DRY_RUN=1`、`SLAPPER_INTRUDER_DIR`、`SLAPPER_ICLOUD_DIR` | 相機改用產生的 JPEG；照片與 iCloud 資料夾改到指定位置 |
| `SLAPPER_RESTORE_JOURNAL` | restore journal 的檔案路徑（預設 `<support>/Slapper/restore-journal.json`） |
| `SLAPPER_KEEPAWAKE_DRY_RUN=1` | 只作用在 guard 模式：模擬 `pmset`，可以非 root 執行 |
| `SLAPPER_DEBUG_ACTIONS` | 模擬 UI 動作（`DebugActions.swift`）；包含 `antiTheft.arm`、`antiTheft.disarm`、`keepAwake.on/off/repair`、`testSiren`、`testSelfie`、`motionCues.recenter/reset`、`lidEffects.preview`、`setting=<開關>:<on/off>`（含 `antiTheft.usbTriggers`、`motionCues.runInLowPowerMode`、`lidEffects.runInLowPowerMode`） |

`SLAPPER_DEBUG_EVENTS` 另外支援：`accel=<x>:<y>:<z>[:<秒>]`（模擬加速度計串流，100 Hz，和真實樣本走同一條路：拍打偵測、防盜、Motion Cues；只在 `SLAPPER_NO_SENSORS` 時可用）、`lowpower.on`／`lowpower.off`（EnergyPolicy 的低電量模式）；`lock`、`unlock`、`tamper` 交給防盜。完整文法見 DEVELOPMENT.md。

  記錄檔只寫決策（例如 `usb burst attach port=1 devices=2 rule="隨身碟" score=6 sound=custom-x/a.caf verdict=play`），不寫原始資料。

---

## 15. 相容性

- `Sources/SlapCore/Contracts.swift` 和 `Sources/SlapCore/ContractsV2/` 是各模組共用的型別。它們同時決定設定檔（`settings.v2`）和音效包 `manifest.json` 的格式，所以盡量只新增、不改名也不移除；非改不可時要提高 `schemaVersion` 並加遷移步驟（§6）。
- 感測器守護行程的命令列格式（`--slapper-sentinel <還原值> <父行程 pid>`，stdin 收到 `ok` 就離開）要維持相容：更新 App 時，執行中的舊版可能會用新的執行檔重新啟動守護行程。
- `Tests/*/…ContractTests.swift` 會在公開介面改變時讓編譯失敗，用來擋下不小心的破壞。
