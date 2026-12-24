# 金屬（平底鍋、鐵砧、鑼） — 音效來源與授權

本音效包的所有音檔都來自 [Freesound](https://freesound.org)，使用各音效頁面公開的 HQ 預覽檔（MP3 128 kbps）再加工。授權以下載當天（2026-10-18）音效頁面標示為準。

共同的加工步驟（以本機 AVFoundation 工具處理）：轉單聲道 48 kHz；30 Hz 高通去直流；去除頭尾靜音（約峰值 −45 dB，金屬類 −55 dB 以保留餘韻），並略過開頭微弱的前音以降低拍打後的反應延遲，保留 5 ms 前導；最多 5 ms 淡入、10 ms 以上淡出；超過 2.5 秒的截短並加長淡出；同包內依 K-weighted（BS.1770）主體 RMS 正規化到約 −16 dBFS（輕拍級再 −2 dB）；look-ahead 限制器把峰值壓在 −1 dBFS；TPDF dither 後輸出 16-bit little-endian PCM、48 kHz、單聲道 CAF。

`slap` 群組收錄全部音檔，順序由輕到重（escalation 模式使用）；`slap.tap`／`slap.slap`／`slap.punch` 分別是輕拍／拍打／重擊三級。

| 檔名 | 等級 | 原始標題 | 作者 | 來源頁面 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `slap_01.caf` | 輕拍 | hit - metallic 01.wav | Anthousai | <https://freesound.org/people/Anthousai/sounds/406562/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_02.caf` | 輕拍 | PanHit_01.wav | Faulkin | <https://freesound.org/people/Faulkin/sounds/336264/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_03.caf` | 輕拍 | metal bowl - hit - with wooden spoon 01.wav | Anthousai | <https://freesound.org/people/Anthousai/sounds/405665/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_04.caf` | 輕拍 | Bell Ding | Natty23 | <https://freesound.org/people/Natty23/sounds/411749/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_05.caf` | 輕拍 | Bing1.wav | BMacZero | <https://freesound.org/people/BMacZero/sounds/96132/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_06.caf` | 拍打 | pot hit 1.wav | ryancacophony | <https://freesound.org/people/ryancacophony/sounds/202016/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_07.caf` | 拍打 | Skillet Hit | tm1000 | <https://freesound.org/people/tm1000/sounds/161657/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_08.caf` | 拍打 | Richcraft - Frying pan hit | richcraftstudios | <https://freesound.org/people/richcraftstudios/sounds/772701/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_09.caf` | 拍打 | frying pan.mp3 | Taira Komori | <https://freesound.org/people/Taira%20Komori/sounds/215017/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_10.caf` | 拍打 | Anvil Hit 1 | michorvath | <https://freesound.org/people/michorvath/sounds/270589/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_11.caf` | 拍打 | Anvil - Lokomo 125 kg - Hammer on 6mm steel 1 time short | ldezem | <https://freesound.org/people/ldezem/sounds/386130/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_12.caf` | 拍打 | Large Anvil & Steel Hammer 4.wav | Benboncan | <https://freesound.org/people/Benboncan/sounds/103632/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_13.caf` | 拍打 | Metallic Clang.aif | jasonLON | <https://freesound.org/people/jasonLON/sounds/125404/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_14.caf` | 重擊 | Metal Hit Cartoon | Johnnyfarmer | <https://freesound.org/people/Johnnyfarmer/sounds/209771/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_15.caf` | 重擊 | ANI Big Pipe Hit | ani_music | <https://freesound.org/people/ani_music/sounds/244983/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_16.caf` | 重擊 | Deep metal clang | BlenderDiplom | <https://freesound.org/people/BlenderDiplom/sounds/201094/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_17.caf` | 重擊 | Trash Can Hit 02 Top | Ev-Dawg | <https://freesound.org/people/Ev-Dawg/sounds/336220/> | [CC BY 3.0](http://creativecommons.org/licenses/by/3.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_18.caf` | 重擊 | Small Gong_Soft Hit_RAW | cabled_mess | <https://freesound.org/people/cabled_mess/sounds/369428/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_19.caf` | 重擊 | FragSound Gong | obstgegenrechz | <https://freesound.org/people/obstgegenrechz/sounds/267980/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_20.caf` | 重擊 | Metallic Slam (Anvil) | OOF9 | <https://freesound.org/people/OOF9/sounds/841804/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF; 備註：作者說明：由公眾領域音效與 FluidR3_GM 音色庫的教堂鐘聲混製 |

## 姓名標示

以下作者的作品採 Creative Commons 姓名標示授權，依授權條款在此標示（標題、作者、來源連結、授權如上表；本包對原檔做了上表所列的修改）：

- Benboncan（CC BY 4.0）
- Ev-Dawg（CC BY 3.0）
- Natty23（CC BY 4.0）
- Taira Komori（CC BY 4.0）
- richcraftstudios（CC BY 4.0）

CC0 1.0 的作品依其授權不需要姓名標示，仍列在上表以示感謝。
