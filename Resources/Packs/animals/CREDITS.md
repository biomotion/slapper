# 動物派對（貓狗鴨雞牛豬） — 音效來源與授權

本音效包的所有音檔都來自 [Freesound](https://freesound.org)，使用各音效頁面公開的 HQ 預覽檔（MP3 128 kbps）再加工。授權以下載當天（2026-10-18）音效頁面標示為準。

共同的加工步驟（以本機 AVFoundation 工具處理）：轉單聲道 48 kHz；30 Hz 高通去直流；去除頭尾靜音（約峰值 −45 dB，金屬類 −55 dB 以保留餘韻），並略過開頭微弱的前音以降低拍打後的反應延遲，保留 5 ms 前導；最多 5 ms 淡入、10 ms 以上淡出；超過 2.5 秒的截短並加長淡出；同包內依 K-weighted（BS.1770）主體 RMS 正規化到約 −16 dBFS（輕拍級再 −2 dB）；look-ahead 限制器把峰值壓在 −1 dBFS；TPDF dither 後輸出 16-bit little-endian PCM、48 kHz、單聲道 CAF。

`slap` 群組收錄全部音檔，順序由輕到重（escalation 模式使用）；`slap.tap`／`slap.slap`／`slap.punch` 分別是輕拍／拍打／重擊三級。

| 檔名 | 等級 | 原始標題 | 作者 | 來源頁面 | 授權 | 修改 |
|---|---|---|---|---|---|---|
| `slap_01.caf` | 輕拍 | Cute Kitten Meow | Breviceps | <https://freesound.org/people/Breviceps/sounds/448084/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_02.caf` | 輕拍 | Pig Grunt | qubodup | <https://freesound.org/people/qubodup/sounds/442907/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF; 備註：原檔是 CC0 “Angry Pig Oinking” by Jofae（<https://freesound.org/people/josepharaoh99/sounds/352698/>）的 remix |
| `slap_03.caf` | 輕拍 | single quack from a duck | Mikes-MultiMedia | <https://freesound.org/people/Mikes-MultiMedia/sounds/418509/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF; 備註：原檔擷取自 CC0 “ducks1.wav” by squashy555（<https://freesound.org/people/squashy555/sounds/244329/>） |
| `slap_04.caf` | 輕拍 | Single Dog Bark | kwahmah_02 | <https://freesound.org/people/kwahmah_02/sounds/277058/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_05.caf` | 輕拍 | Cat Meow | Mafon2 | <https://freesound.org/people/Mafon2/sounds/436541/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF |
| `slap_06.caf` | 輕拍 | Pig Oink | qubodup | <https://freesound.org/people/qubodup/sounds/442906/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised (−2 dB, light tier), peak-limited to −1 dBFS; 16-bit CAF; 備註：原檔是 CC0 “Angry Pig Oinking” by Jofae（<https://freesound.org/people/josepharaoh99/sounds/352698/>）的 remix |
| `slap_07.caf` | 拍打 | Cartoon - Duck Quack | Breviceps | <https://freesound.org/people/Breviceps/sounds/445960/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_08.caf` | 拍打 | DogYelp.wav | TobiasKosmos | <https://freesound.org/people/TobiasKosmos/sounds/163280/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_09.caf` | 拍打 | cat meow | tuberatanka | <https://freesound.org/people/tuberatanka/sounds/110011/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0 s–1.4 s; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_10.caf` | 拍打 | Small Dog Bark 01 | noctaro | <https://freesound.org/people/noctaro/sounds/242414/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_11.caf` | 拍打 | Chicken Single Alarm Call | Rudmer_Rotteveel | <https://freesound.org/people/Rudmer_Rotteveel/sounds/316920/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.15 s–end; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_12.caf` | 拍打 | Cat Hissing | aunrea | <https://freesound.org/people/aunrea/sounds/485952/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_13.caf` | 拍打 | z-moo01.wav | Zozzy | <https://freesound.org/people/Zozzy/sounds/59245/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; excerpt 0.15 s–end; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_14.caf` | 拍打 | Chihuahua Puppy Whine | AustinXYZ | <https://freesound.org/people/AustinXYZ/sounds/350593/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_15.caf` | 拍打 | shocked duck.wav | crazyduckman | <https://freesound.org/people/crazyduckman/sounds/185550/> | [CC BY 3.0](http://creativecommons.org/licenses/by/3.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_16.caf` | 重擊 | Moo 3 - Moo Moo the Cow | manofham | <https://freesound.org/people/manofham/sounds/700380/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_17.caf` | 重擊 | Pig Squealing Sound Effect | Mastersoundboy2005 | <https://freesound.org/people/Mastersoundboy2005/sounds/770339/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_18.caf` | 重擊 | Rooster Crow 1 | BenjaminNelan | <https://freesound.org/people/BenjaminNelan/sounds/435508/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_19.caf` | 重擊 | Cat, Screaming, A.wav | InspectorJ | <https://freesound.org/people/InspectorJ/sounds/415209/> | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |
| `slap_20.caf` | 重擊 | Pig - Scream 5 - 96kHz.wav | JarredGibb | <https://freesound.org/people/JarredGibb/sounds/233151/> | [CC0 1.0](http://creativecommons.org/publicdomain/zero/1.0/) | MP3 preview → mono 48 kHz; silence trimmed, fades; loudness-normalised, peak-limited to −1 dBFS; 16-bit CAF |

## 姓名標示

以下作者的作品採 Creative Commons 姓名標示授權，依授權條款在此標示（標題、作者、來源連結、授權如上表；本包對原檔做了上表所列的修改）：

- InspectorJ（CC BY 4.0）
- TobiasKosmos（CC BY 4.0）
- crazyduckman（CC BY 3.0）
- noctaro（CC BY 4.0）

CC0 1.0 的作品依其授權不需要姓名標示，仍列在上表以示感謝。
