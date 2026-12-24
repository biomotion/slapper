# Slapper

拍一下 MacBook 就會叫的 macOS 選單列小工具。另外還有 USB 插拔、開闔蓋子、充電器音效、防盜警報、暈車輔助和闔蓋畫面效果，每個功能都能各自開關。

功能模仿商業軟體 [SlapMac](https://slapmac.com)，程式是用 Swift 另外寫的。**本專案與 SlapMac 及其開發者無關**，也沒有使用它的程式碼、音檔或圖像；畫面效果和暈車輔助的動畫參數參考了它官網的公開 demo（見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。

介面目前只有繁體中文。

<p>
  <img src="docs/images/menu.png" width="280" alt="選單面板：聲音、防盜、畫面三組功能，每一列各有開關和設定連結">
  <img src="docs/images/settings-slap.png" width="480" alt="「拍打」設定頁：觸發力道、冷卻時間、依力道調整音量、試拍看看">
</p>

*（圖片由測試程式離屏繪製，實機上打開的開關會是系統強調色。）*

## 目前狀態

個人專案，版本 0.2.0，使用前請先知道：

- **只在一台 MacBook Air（M5）、macOS 27 上開發和檢查過**，其他機型和 macOS 版本都沒試過。
- **自動測試涵蓋程式邏輯，但實機操作還沒有完整驗證**，例如拍打手感、真正的 USB 插拔、闔蓋睡眠、防盜警報、相機和闔蓋不睡。
- **拍打的觸發門檻還沒校正**，沿用別人在 MacBook Pro 上量的數字。太鈍或太靈敏時，請調「設定 › 拍打 › 觸發力道」。
- **App 沒有經過 Apple 公證**，第一次打開會被 macOS 擋下，要手動允許（見[安裝](#安裝)）。

## 需求

- 有內建動作感測器的 Apple Silicon MacBook。依其他開源專案的回報，M1 Pro／Max 和 M2 以後的機型有，M1 MacBook Air、Intel Mac 和桌上型 Mac 沒有。
- macOS 14.6 以上。
- 只有自己編譯時才需要 Command Line Tools（Swift 6），不需要 Xcode。

## 安裝

### 下載 DMG

1. 到 [Releases](https://github.com/biomotion/slapper/releases/latest) 下載 `.dmg` 檔並打開，把 Slapper 拖到「應用程式」資料夾。
2. 打開 Slapper。第一次會被 macOS 擋下：到「系統設定 › 隱私權與安全性」，往下捲，在 Slapper 那一行按「仍要打開」。
3. 看螢幕右上角選單列的 ✋，照歡迎流程走：調主音量、選用途、試拍一下。

**更新**：結束 Slapper，下載新的 DMG，拖進「應用程式」取代舊的。設定、拍打次數和匯入的音效包都會保留。

想要每次登入都自動打開：✋ › 設定… › 一般 › 打開「登入時自動打開」。

### 從原始碼安裝

1. 打開「終端機」，裝好 Command Line Tools。已經裝過會顯示 `already installed`，直接下一步：

   ```bash
   xcode-select --install
   ```

2. 下載原始碼並安裝。請放在**路徑沒有空白**的資料夾：

   ```bash
   git clone https://github.com/biomotion/slapper.git
   cd slapper
   make setup
   ```

   第一次編譯要幾分鐘，過程中看到 `ld: warning … not found` 是正常的。完成後 Slapper 會裝在 `~/Applications/Slapper.app` 並自動打開，接著照歡迎流程走。

**更新**：在專案資料夾執行 `git pull && make setup`。

**自己做 DMG**：執行 `make dmg`，會在 `dist/` 產生拖曳安裝的 DMG。

## 怎麼用

點選單列的 ✋ 打開選單面板。每個功能一行，右邊是開關，› 會打開它的設定頁。功能開著卻被別的條件暫停時，會用橘字寫出原因。

| 功能 | 做什麼 | 預設 |
|---|---|---|
| 拍打模式 | 拍一下就出聲，越用力越大聲。內建 10 組拍打音效包，也能匯入自己的聲音。 | 開 |
| USB 插拔音效 | 插入、拔除 USB 裝置時出聲，可以依裝置指定不同聲音。 | 關 |
| 蓋子吱嘎聲 | 慢慢開闔蓋子時像老木門一樣響。 | 關 |
| 開蓋／闔蓋音效 | 打開、闔上蓋子時各響一聲。 | 關 |
| 充電器音效 | 接上、拔掉充電器時出聲，可以依充電器指定不同聲音。 | 關 |
| 防盜模式 | 鎖定螢幕 10 秒後開始警戒，有人移動或開闔 Mac 就響警笛，用 Touch ID 或密碼解除。另外可以開啟入侵者自拍，以及闔上蓋子也不睡眠（實驗性）。 | 關 |
| 暈車輔助 | 坐車時，螢幕兩側的圓點跟著車子加速、煞車、轉彎移動。 | 關 |
| 畫面效果 | 闔上蓋子時桌面跟著往後倒、變模糊、變暗。 | 關 |

蓋子相關的功能需要蓋子角度感測器，沒有的機型在選單面板上不會出現。每個開關的位置和預設值見 [docs/FEATURES.md](docs/FEATURES.md)。

### 匯入自己的音效

把音檔或整個資料夾拖到「設定 › 音效包 › 匯入自訂音效」。支援 wav、aiff、caf、m4a、mp3、flac、ogg（Opus）。

檔名決定用途，後面只能再加編號；其他檔名都當成一般的拍打聲：

| 檔名 | 用途 |
|---|---|
| `slap-tap`、`slap-slap`、`slap-punch` | 輕拍、拍打、重擊 |
| `usb-attach`、`usb-detach` | USB 插入、拔除 |
| `open`、`close` | 開蓋、闔蓋 |
| `charger-in`、`charger-out` | 接上、拔掉充電器 |

同一種用途可以放很多個檔案，用編號區分，例如 `slap-punch_01.wav`、`slap-punch_02.wav`。

匯入後在「設定 › 音效包」選用。只有開蓋、闔蓋、USB 或充電器聲音的音效包，要到那個功能的設定分頁指定。

## 使用前請注意

- **會改動全系統共用的感測器狀態。** macOS 沒有公開的加速度計 API，Slapper 用的是未公開的 IORegistry 屬性。結束或當掉時會自動把感測器關回去，但 Apple 之後的更新可能讓它失效，也可能和其他讀取同一個感測器的 App 互相影響。
- **動作感測器的資料很敏感。** 有研究指出，可以從機身震動推測打字內容。Slapper 只在記憶體裡處理，不記錄也不傳送原始資料；但校正工具（`make calibrate`）會把原始資料存在本機，請不要分享那些檔案。
- **防盜模式很大聲，而且會改系統設定。** 預設會換掉桌布，警報時會把系統音量調到至少 75%。這些變更都會先記錄，解除、結束或下次打開時還原。它是嚇阻用的小工具，不是保全服務。
- **「闔上蓋子時也不睡眠」會以 root 執行 `pmset`。** 每次開啟都要輸入管理員密碼。放在包包裡可能過熱，請小心使用。
- **連擊的螢幕閃光**預設關閉，有光敏性癲癇病史的人請不要開啟。

## 隱私與權限

不連網、不收集資料。拍打功能不需要任何權限，其他權限只在你打開對應功能時才會詢問：

| 權限 | 用在哪裡 |
|---|---|
| 相機 | 入侵者自拍。只拍靜態照片，存在 `~/Pictures/Slapper/Intruders`，可以選擇同時複製到 iCloud 雲碟 |
| 螢幕錄製 | 畫面效果，以及暈車輔助的「簡約」外觀。畫面只在記憶體裡處理，不存檔 |
| 管理員密碼 | 闔上蓋子時也不睡眠 |
| Touch ID 或密碼 | 解除防盜警戒 |

記錄檔在 `~/Library/Logs/Slapper`，只記判斷結果，包括插拔過的 USB 裝置名稱與型號（不含序號）。

## 疑難排解

- **看不到 ✋**：選單列圖示太多時可能被瀏海擋住，關掉幾個不用的選單列 App 再看看。
- **拍了沒聲音**：看選單面板上方是否寫「正在偵測拍打」，確認主音量不是 0%、Mac 沒有靜音，再把「觸發力道」往左調，用「試拍看看」確認。
- **打字也會響**：把「觸發力道」往右調，並確認「設定 › 拍打 › 進階 › 打字時不算拍打」開著。
- **密碼視窗寫的是 osascript**：這是正常的，Slapper 透過它向 macOS 要管理員權限。
- **桌布或音量沒有還原**：再打開一次 Slapper 就會還原；當時沒接上的螢幕或耳機，會在接回來時還原。
- **`make setup` 說 Slapper 沒有結束**：從 ✋ 選單按「結束 Slapper」，再執行一次。

## 移除

先在「設定 › 一般」關掉「登入時自動打開」，再結束 Slapper。

用 DMG 安裝的，把「應用程式」裡的 Slapper 丟到垃圾桶。從原始碼安裝的，到專案資料夾執行：

```bash
make uninstall   # 只移除 App，保留設定、記錄檔和入侵者照片
make purge       # 連設定、記錄檔和匯入的音效包一起刪（入侵者照片仍會保留）
```

## 開發與貢獻

```bash
make test        # 跑單元測試
make app         # 組裝 dist/Slapper.app
```

- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)：建置、測試、除錯、設定檔與專案結構
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)：設計與各子系統的行為
- [tools/CALIBRATION.md](tools/CALIBRATION.md)：用自己的機器校正拍打門檻

歡迎開 issue 或 PR。送 PR 前請先跑過 `make test`。新增音檔只收 CC0、CC BY 或 CC BY-SA，並在該音效包的 `CREDITS.md` 寫明出處。請不要上傳感測器的原始錄製檔。

## 授權與致謝

程式碼採用 [MIT License](LICENSE)。**音效不在 MIT 的範圍內**：`Resources/Packs` 裡的每個音檔各有自己的授權（CC0、CC BY 3.0／4.0、CC BY-SA 4.0），作者和出處列在各音效包的 `CREDITS.md`，再散布時請保留。

拍打偵測、連拍升級和蓋子吱嘎聲參考了這些開源專案，詳見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)：

- [taigrr/spank](https://github.com/taigrr/spank)、[taigrr/apple-silicon-accelerometer](https://github.com/taigrr/apple-silicon-accelerometer)
- [olvvier/apple-silicon-accelerometer](https://github.com/olvvier/apple-silicon-accelerometer)
- [samhenrigold/LidAngleSensor](https://github.com/samhenrigold/LidAngleSensor)
- [AbdullahFID/MacSlapApp](https://github.com/AbdullahFID/MacSlapApp)

SlapMac 是其開發者的產品名稱，這裡只用來說明本專案模仿的對象。
