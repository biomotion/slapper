# 放屁（噗～到轟隆） — 音效來源與授權

本音效包的所有音檔都來自 [Freesound](https://freesound.org)，使用各音效頁面公開的 HQ 預覽檔（MP3 128 kbps）再加工。授權以下載當天（2026-10-18）音效頁面標示為準。

共同的加工步驟（以本機 AVFoundation 工具處理）：轉單聲道 48 kHz；30 Hz 高通去直流；去除頭尾靜音（約峰值 −45 dB，金屬類 −55 dB 以保留餘韻），並略過開頭微弱的前音以降低拍打後的反應延遲，保留 5 ms 前導；最多 5 ms 淡入、10 ms 以上淡出；超過 2.5 秒的截短並加長淡出；同包內依 K-weighted（BS.1770）主體 RMS 正規化到約 −16 dBFS（輕拍級再 −2 dB）；look-ahead 限制器把峰值壓在 −1 dBFS；TPDF dither 後輸出 16-bit little-endian PCM、48 kHz、單聲道 CAF。

`slap` 群組收錄全部音檔，順序由輕到重（escalation 模式使用）；`slap.tap`／`slap.slap`／`slap.punch` 分別是輕拍／拍打／重擊三級。

| 檔名 | 等級 | 原始標題 | 作者 | 來源頁面 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `slap_01.caf` | 輕拍 | Raspberry.aif | oldedgar | <https://freesound.org/people/oldedgar/sounds/97979/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_02.caf` | 輕拍 | fart.mp3 | MacKaffee | <https://freesound.org/people/MacKaffee/sounds/326143/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_03.caf` | 輕拍 | fartie.wav | KK Slider | <https://freesound.org/people/KK%20Slider/sounds/97737/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_04.caf` | 輕拍 | Fart.mp3 | TeddyFerguson | <https://freesound.org/people/TeddyFerguson/sounds/610067/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_05.caf` | 輕拍 | fart 5.mp3 | Flash_Shumway | <https://freesound.org/people/Flash_Shumway/sounds/113763/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_06.caf` | 拍打 | Nasty fart | SamsterBirdies | <https://freesound.org/people/SamsterBirdies/sounds/645339/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_07.caf` | 拍打 | FART.aif | Manicciola | <https://freesound.org/people/Manicciola/sounds/121783/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_08.caf` | 拍打 | petfoireux.wav | krwoox | <https://freesound.org/people/krwoox/sounds/36958/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0 s–0.8 s; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_09.caf` | 拍打 | Fart 3 | Breviceps | <https://freesound.org/people/Breviceps/sounds/446000/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_10.caf` | 拍打 | wet fart.mp3 | kuchtaa | <https://freesound.org/people/kuchtaa/sounds/555418/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_11.caf` | 拍打 | Whoopee Cushion, Long, A.wav | InspectorJ | <https://freesound.org/people/InspectorJ/sounds/402628/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_12.caf` | 拍打 | Short Squeaky Fart | BipolarBad | <https://freesound.org/people/BipolarBad/sounds/759915/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.35 s–end; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_13.caf` | 拍打 | POOT.MP3 | IFartInUrGeneralDirection | <https://freesound.org/people/IFartInUrGeneralDirection/sounds/38594/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_14.caf` | 重擊 | MY FART.wav | IFartInUrGeneralDirection | <https://freesound.org/people/IFartInUrGeneralDirection/sounds/37733/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_15.caf` | 重擊 | Superbly Realistic Flatulence, A.wav | InspectorJ | <https://freesound.org/people/InspectorJ/sounds/400715/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_16.caf` | 重擊 | FARTDsgn-Blue Snowball Microphone, MCU_Low, Squeaky_Nicholas Judy_TDC | designerschoice | <https://freesound.org/people/designerschoice/sounds/807505/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_17.caf` | 重擊 | grim fart.wav | Walter_Odington | <https://freesound.org/people/Walter_Odington/sounds/26216/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_18.caf` | 重擊 | Loud Fart Farting Human Sounds | deleted_user_7146007 | <https://freesound.org/people/deleted_user_7146007/sounds/383776/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.7 s–end; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_19.caf` | 重擊 | Fart With Reverb.mp3 | TV_LING | <https://freesound.org/people/TV_LING/sounds/523468/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_20.caf` | 重擊 | delphis FART 03.wav | delphidebrain | <https://freesound.org/people/delphidebrain/sounds/48449/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |

## 姓名標示

以下作者的作品採 Creative Commons 姓名標示授權，依授權條款在此標示（標題、作者、來源連結、授權如上表；本包對原檔做了上表所列的修改）：

- IFartInUrGeneralDirection（CC BY 4.0）
- InspectorJ（CC BY 4.0）
- delphidebrain（CC BY 4.0）
- designerschoice（CC BY 4.0）

CC0 1.0 的作品依其授權不需要姓名標示，仍列在上表以示感謝。
