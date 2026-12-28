# Solo GPU AV2 を再生・出力する / Playback and export

## 再生 / Player

**`build\av2-player\play_av2.cmd` をダブルクリックして動画を選択**します。動画をこのファイルにドラッグしても再生できます。プロジェクトの `tools\play_av2.cmd` からも起動できます。Escで終了、スペースで一時停止します。

Double-click `play_av2.cmd` to choose a file, or drop an AV2 file onto it. Keep the executables, DLLs and shader assets together. There is no need to add MSYS2 to PATH. This installation leaves VLC, MPC-HC and `C:\FFMPEG\BIN` unchanged.

| 入力 / Input | 映像と音声 / Video and audio |
|---|---|
| `.obu` | Solo AV2 Section 5、映像のみ。時刻情報がないため既定60 fps |
| `.ivf` | `AV02`、映像のみ。ヘッダーのフレームレートを使用 |
| `.mkv` | `V_AV2` とAAC。今回のビルド向けのマッピング |
| `.mp4` | `av02` と `av2C`、AAC。単層のSolo AV2を検証 |

```powershell
.\tools\play_av2.cmd "D:\Videos\capture.mp4"
.\build\av2-player\ffplay.exe -autoexit -f av2 -framerate 30 -i capture.obu
```

AV1にも `.obu` ファイルがあります。ランチャーはAV2用です。関連付けを希望する場合だけ `pwsh -File tools/register_av2_player.ps1` を実行します。現在のユーザーの `.obu` に限って登録します。既定のアプリがある場合は「プログラムから開く」で選択してください。導入時には関連付けを変更していません。

## 復号の選択

既定は NASM 版 dav2d の 4 スレッド。AV2-4 で同じ 1080p60、8 Mbps、600 枚の映像を実際に ffplay で表示したとき、平均 CPU 使用率は既定で 3.61%、RTX 5070 Ti の Vulkan 復号で 4.84% だった。250 ms 区間での最大はそれぞれ 10.15%、8.18%。平均 CPU が低い既定を維持した。Vulkan 版も同じランチャーで選べる。設定は現在の PowerShell セッション内で有効。

```powershell
$env:SOLO_AV2_DEC = "gpu"
$env:SOLO_AV2_GPU = "0"   # この環境では RTX。1 は Radeon
.\build\av2-player\play_av2.cmd "D:\Videos\capture.mp4"
$env:SOLO_AV2_DEC = "cpu"
$env:SOLO_AV2_THREADS = "4"
.\build\av2-player\play_av2.cmd "D:\Videos\capture.mp4"
```

AV2-4 の Vulkan 版は最大 2 枚を順に投入し、古い順に I420 を取り出す。キーフレーム境界とファイル末尾では残った画像を回収する。エラー時に CPU で再復号する場合も、表示済みの画像だけを飛ばす。初回のパイプライン作成には時間がかかる。連続計測でキャッシュを再利用する場合は `SOLO_AV2_DEC_CACHE` に書き込み可能なローカルの専用ファイルを指定する。複数プロセス間で同じファイルに同時に書き込まないこと。SDL が対応していれば YUV テクスチャで表示する。色指定のない映像はリミテッドレンジ、720 ライン以上は BT.709、それ未満は SMPTE 170M として扱う。

FFmpeg からは入力の前に `-c:v anygpu_solo_av2_dec`、ffplay からは `-vcodec anygpu_solo_av2_dec` を指定する。Solo の範囲外の構文や Vulkan 初期化失敗では dav2d に自動で切り替わる。検証専用の `SOLO_AV2_REQUIRE_GPU=1` は切り替えを禁止し、`SOLO_AV2_FORCE_FALLBACK=17` は 0 起算の 17 枚目に切り替えを要求する。通常の再生ではどちらも環境変数から削除する。

## FFmpeg / FFprobe

`build\ffmpeg-solo` と `build\av2-player` の3本は同一です。ローカルファイルとパイプ用のビルドで、AV1エンコーダーも含みます。H.264/HEVC入力やネットワーク配信には対応していません。AV2の復号はdav2dとVulkan Computeから選択できます。符号化はVulkan Computeで行います。

Run these commands from the project root. Raw input is 8-bit planar 4:2:0. Use `-pix_fmt nv12` for NV12 and `-b:v 0` for a fixed quantizer.

```powershell
$ff = ".\build\av2-player\ffmpeg.exe"
& $ff -f rawvideo -pix_fmt yuv420p -s 1920x1080 -framerate 60 -i input.yuv -c:v anygpu_solo_av2 -preset quality -b:v 8M -g 120 out.obu
& $ff -i input.y4m -c:v anygpu_solo_av2 -gpu 1 -preset fast -b:v 0 -qindex 126 out.ivf
& $ff -i input.y4m -i audio.wav -c:v anygpu_solo_av2 -preset balanced -b:v 8M -c:a aac -b:a 192k -shortest out.mkv
& $ff -i out.mkv -c copy -movflags +faststart out.mp4
& $ff -i out.mp4 -map 0:v:0 -c:v copy -f av2 extracted.obu
& $ff -i out.mkv -map 0:v:0 -c:v copy extracted.ivf
& $ff -c:v libdav2d -i out.mp4 -map 0:v:0 -fps_mode passthrough -f md5 -
.\build\av2-player\ffprobe.exe -v error -show_streams out.mp4
```

| Preset | CLI equivalent |
|---|---|
| `quality`（既定） | `--tools 191`、自動タイル |
| `balanced` / `quality-16x8` | `--tools 191 --tiles 16x8` |
| `fast` | dGPUは `--tools 199`、Vulkanのデバイス種別が内蔵GPUなら `--tools 197` |

既定は8,000 kbps、GOP 120、Q 110。幅と高さは16～8192の偶数でGPUのメモリ制限を受けます。レート制御には最も近い整数fpsを使い、コンテナ時刻には分数を保持します。CBRは目標値で、短い区間では変動します。

## AviUtl2

再起動後、出力プラグインの **AnyGPU Solo AV2 (Vulkan Compute)** を選択します。設定画面でGPU番号、プリセット、CBRまたは固定Q、ビットレート、Q、GOP、AACビットレートを変更できます。GOP 0は約2秒です。音声付きで保存するには音声のあるプロジェクトで `.mkv` または `.mp4` を指定します。

Choose the AV2 plugin after restarting AviUtl2. OBU and IVF are video-only. MKV and MP4 include optional AAC. The intermediate WAV must fit in a 32-bit RIFF file. Set `SOLO_AV2_FFMPEG` to the full path of an alternative AV2-enabled FFmpeg if needed.

- `C:\ProgramData\aviutl2\Plugin\anygpuav2_solo.auo2`
- 同じフォルダーに `solo_av2.spv` と `av2_tables.bin`
- 専用の `anygpuav2_ffmpeg\ffmpeg.exe` とランタイムDLL。通常のPATHは検索しません。失敗した場合はこのフォルダーと空き容量を確認してください。

## OBS Studio 33

**映像のみの専用録画**です。OBSを再起動し、「ツール → スクリプト → ＋」で `integrations\obs\record_av2.lua` を追加します。出力先を選択し、スクリプトの **Start AV2** と **Stop AV2** で録画します。ファイル名は日時付きで、既存ファイルは上書きしません。**Apply bitrate + force keyframe** でビットレートを更新し、次のフレームをキーにします。60 fps以外の録画には再生時に `-framerate` を指定します。

OBS 33 uses its own FFmpeg libraries. Its standard MP4/FLV paths and bundled FFmpeg muxer cannot record or stream this codec. The separate `anygpuav2_file_output` accepts one AV2 video encoder and writes raw OBU. Load `record_av2.lua` under Tools → Scripts. For audio, mux a synchronized WAV separately using the local FFmpeg.

```powershell
& $ff -f av2 -framerate 60 -i recording.obu -i audio.wav -c:v copy -c:a aac -b:a 192k -shortest recording.mp4
```

モジュール、シェーダー、表、Luaの配置先は `C:\ProgramData\obs-studio\plugins\anygpuav2_solo\bin\64bit\` です。OBSのエンコーダーIDは `anygpuav2_solo`、codecは `av2`。専用出力の `path` に新規の `.obu` ファイルを指定します。OBS 33の `encoder_frame` にはキー要求欄がないため、設定 `keyframe_request` の値を変えると次のフレームに反映します。

## ビルドと検証 / Build and verification

Windows x64、Visual Studio Build Tools、Vulkan SDK、Python、Git、MSYS2 MinGW64のGCC/G++・Meson・Ninja・SDL2とMSYS make、NASMが必要です。リポジトリ直下の `deps/nasm-2.16.03/nasm.exe` または PATH 上の NASM を使用します。OBSはAV1と共通の `build/obs-dev/obs.lib` と `obsconfig.h` を使用します。検証には `build/real/captureB.yuv` と `build/dav2d/tools/dav2d.exe` が必要です。

```powershell
pwsh -File tools/build_solo_av2.ps1 --snapshot-only
pwsh -File tools/build_solo_av2_core.ps1
pwsh -File tools/build_ffmpeg_solo.ps1 -Configure -KeepSrc
pwsh -File tools/build_aviutl2_solo_av2.ps1
pwsh -File tools/build_obs_solo_av2.ps1
pwsh -File tools/install_av2_player.ps1 -Plugins
python tools/verify_av2_integrations.py
```

`-Plugins` を省くとプレーヤーのみ配置します。OBSの検証先を変更する場合は `--obs-bin "C:\Program Files\obs-studio\bin\64bit"` を指定します。Linux用は `bash tools/build_solo_av2_core.sh`、`bash tools/build_obs_solo_av2.sh` でビルドします。Linuxでの実行は未検証です。

The C API in `src/solo_av2_api.h` returns one complete temporal unit per frame. Copy the packet before the next encode. The `av2C` payload remains valid until destroy. Two zero bytes encode version and count-minus-one, followed by the length-prefixed sequence OBU. A private frame-zero submission obtains this header. The first real frame resets GPU state.

FFmpegのパッチは `build/ffmpeg-solo-src` に適用し、MinGW用オブジェクトを `build/ffmpeg-mingw`、静的dav2dを `build/dav2d-mingw` に作成します。MP4は[AOMediaのAV2バインディング草案](https://aomediacodec.github.io/av2-isobmff/main/index.html)を参照し、サンプル内の区切りを省略して読み出し時に復元します。検証範囲はSoloの単層8-bit 4:2:0とAACです。外部の任意のAV2ファイル、多層映像、他社プレーヤーとの互換性や規格適合認証は対象外です。

[AV2-4 の測定結果](../results/solo-av2-phase4/report.md) ・ [統合試験の手順](../results/solo-av2-integrations/report.md) ・ [AV2第三者表示](solo-av2-notices.md) ・ [AV1第三者表示](solo-notices.md)
