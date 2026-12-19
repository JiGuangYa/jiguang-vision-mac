# JiGuang Vision Windows 第一版规划

- 日期：2026-11-24
- 状态：草案。**先做第 0 阶段实测，结果达标才进入第 1 阶段。**
- 分工：Claude 出方案并审查，Codex 写代码。每个阶段一个分支、一个 PR；上一阶段合并后再开始下一阶段。
- 目标机器：RTX 5060 笔记本（8 GB 显存），Windows 11。

## 1. 为什么做，做到什么程度

### 动机

2026-11-24 在 Apple M4（16 GB）上实测 Mac 版 v1.6.2：

| 场景 | M4 耗时 |
|---|---:|
| 1080p 图片放大到 4K（照片增强 x4plus） | 56.8 秒 |
| 720p 视频 5 秒（120 帧）放大 2×（动漫视频模型） | 约 89 秒，其中 AI 推理约 80 秒 |
| 1080p 30fps 视频 5 秒 RIFE 2× 补帧 | 28 秒 |

换算到实际素材，1 分钟 1080p 动漫视频放大到 4K 约需 1 小时。视频任务约 90% 的时间花在 AI 推理上，所以**显卡快几倍，视频成品基本就快几倍**。这就是做 Windows 版的唯一理由：用 RTX 5060 把视频处理时间压下来。图片超分在 Mac 上已经够用。

### 定位

不是把 Upscayl、Video2X、Flowframes 这些现成软件拼进一个界面。它们本身也只是同一批开源引擎（Real-ESRGAN、RIFE、FFmpeg）的外壳，没有稳定的调用接口，而且多为 AGPL。

Windows 版的做法和 Mac 版相同：**直接调用引擎，再把 Mac 版的流程层搬过来。** 流程层指自动分段、续跑、成品不覆盖已有文件、自动验收（黑帧、冻结、音画不同步、尺寸）。这是免费工具大多没做好、也是 Mac 版花功夫最多的部分。

### 第一版的成功标准

1. 同一段 1 分钟 1080p 动漫视频放大 2× 到 4K，5060 插电时的耗时不超过 M4 的 1/3。
2. 处理中途取消、崩溃或强制结束后，再次启动只处理没完成的文件，不留残余进程和半成品。
3. 每个成品都通过与 Mac 版相同的自动验收。
4. 中文路径、带空格的路径、exFAT U 盘输出都能正常工作。

## 2. 第 0 阶段：先实测再决定（不写产品代码）

目的是用 Windows 官方引擎、和 Mac 完全相同的输入跑同样的命令，看 5060 到底快多少。

### 准备

1. 更新 NVIDIA 驱动，笔记本**插上电源**，Windows 电源模式选“最佳性能”。
2. 下载官方 Windows 版引擎（以发布页实际文件名为准）：
   - Real-ESRGAN：<https://github.com/xinntao/Real-ESRGAN/releases/tag/v0.2.5.0> 中的 `realesrgan-ncnn-vulkan-20220424-windows.zip`
   - RIFE：<https://github.com/nihui/rife-ncnn-vulkan/releases/tag/20221029> 中的 `rife-ncnn-vulkan-20221029-windows.zip`
   - FFmpeg：<https://github.com/BtbN/FFmpeg-Builds/releases> 的 `win64-gpl` 版本，或 `winget install Gyan.FFmpeg`
3. 每个压缩包解压到各自的新目录。

### 生成与 Mac 相同的测试素材

在一个空目录里执行（PowerShell）：

```powershell
ffmpeg -y -f lavfi -i "testsrc2=s=1920x1080,noise=alls=12:allf=t" -frames:v 1 img1080.png
ffmpeg -y -f lavfi -i "testsrc2=s=1280x720:r=24" -t 5 -c:v libx264 -pix_fmt yuv420p vid720.mp4
ffmpeg -y -f lavfi -i "testsrc2=s=1920x1080:r=30" -t 5 -c:v libx264 -pix_fmt yuv420p vid1080.mp4
mkdir f720, f1080, o720, o1080, o4x
ffmpeg -i vid720.mp4 -compression_level 1 f720\%08d.png
ffmpeg -i vid1080.mp4 -compression_level 1 f1080\%08d.png
```

### 设置路径并确认用的是独显

把下面的路径改成实际解压位置，然后在素材目录里执行：

```powershell
$esr   = "D:\bench\realesrgan\realesrgan-ncnn-vulkan.exe"
$esrm  = "D:\bench\realesrgan\models"
$rife  = "D:\bench\rife\rife-ncnn-vulkan.exe"
$rifem = "D:\bench\rife\rife-v4.6"
& $esr -i img1080.png -o probe.png -m $esrm -n realesr-animevideov3 -s 2
```

输出开头会列出 `[0 ...]`、`[1 ...]` 等 GPU。混合显卡笔记本上 `0` 可能是核显，要用 **NVIDIA 那一项的编号**：

```powershell
$gpu = 1   # 换成 NVIDIA 那一项的编号
```

运行期间可以另开窗口执行 `nvidia-smi`，确认进程出现在 5060 上。

### 三组计时（每组先跑一次预热，再计时一次）

```powershell
Measure-Command { & $esr -i f720 -o o720 -m $esrm -n realesr-animevideov3 -s 2 -g $gpu }
Measure-Command { & $esr -i img1080.png -o o4x\out.png -m $esrm -n realesrgan-x4plus -s 4 -g $gpu }
Measure-Command { & $rife -i f1080 -o o1080 -m $rifem -g $gpu }
```

### M4 基准（同样的输入、同样的纯引擎命令，2026-11-24）

| 测试 | 输入 → 输出 | M4 耗时 |
|---|---|---:|
| 动漫视频模型 2× | 120 张 1280×720 → 2560×1440 | 82.7 秒 |
| 照片增强 x4plus 4× | 1 张 1920×1080 → 7680×4320 | 51.4 秒 |
| RIFE v4.6 2× | 150 张 1920×1080 → 300 张 | 14.4 秒 |

### 判定

| 5060 相对 M4 的加速（取三组中较低的两组的平均） | 决定 |
|---|---|
| ≥ 3 倍 | 进入第 1 阶段 |
| 2–3 倍 | 暂停。先用现成工具处理真实素材，或只做第 1–2 阶段的命令行版自己用 |
| < 2 倍 | 不做 Windows 版 |

另外记录：拔掉电源后同样三组的耗时；任务管理器或 `nvidia-smi` 看到的显存占用、功耗和频率；Windows Defender 实时扫描是否明显拖慢大量 PNG 读写。结果写进新仓库的 `docs/BENCHMARKS.md`。

## 3. 范围

### 第一版做

- 三个视频任务：视频超分（2× / 3× / 4×）、RIFE 补帧（2× / 4×）、先超分再补帧。
- 模型：动漫视频（`realesr-animevideov3`）、照片增强（`realesrgan-x4plus`）、照片保真（`realesrnet-x4plus`）、动漫插画（`realesrgan-x4plus-anime`）。
- 编码：NVENC HEVC / H.264，失败时可回退到 CPU 的 x265 / x264；节省空间、均衡、高质量三档。
- 队列：拖入多个视频或文件夹；单个文件失败不影响其他文件；可以只重试失败项。
- 续跑：取消、崩溃、强制结束后只处理未完成的文件。
- 进度：各阶段真实帧数、按本机实测速度校准的剩余时间、任务栏进度、处理期间防止睡眠。

### 第一版不做

| 功能 | 原因 |
|---|---|
| 图片超分 | Mac 版已经够用；引擎相同，v1.1 加起来很便宜 |
| 照片快速模型（x2plus / WDN） | 需要自编译带补丁的引擎，放到第 5 阶段 |
| VOSR 生成式重绘 | 依赖 Core ML，要重新转换模型 |
| 素材类型自动推荐 | 依赖 Apple Vision |
| 壁纸、适配显示器、结果前后对比 | 和视频无关 |
| 自动更新、代码签名、安装器 | 第一版用便携 zip；要发给别人时再做 |
| TensorRT 推理 | 工作量大，第 5 阶段之后单独评估 |
| HDR / 10-bit / 字幕轨 / 可变帧率 | 与 Mac 版一样，处理前明确拒绝并给出建议 |
| AMD、Intel 显卡 | Vulkan 理论上能跑，但不测试、不承诺 |

## 4. 技术选型

### 语言和界面：C# + .NET 10 LTS + WPF

- .NET 10 是 2025 年 11 月发布的长期支持版本。WPF 从 .NET 9 起自带 Fluent 主题，外观不会显得过时。
- 进程管理、Job Object、任务栏进度、磁盘空间、电源状态这些 Windows 能力，在 .NET 里都有成熟写法；`dotnet publish` 可以直接产出不依赖系统运行库的自包含程序。
- 只有一种语言，Codex 写起来稳定，资料也最多。

考虑过、没选的方案：

| 方案 | 不选的原因 |
|---|---|
| WinUI 3 | 打包和部署更麻烦，示例少，调试循环慢 |
| Tauri 2（Rust + 网页界面） | 两种语言；收益是跨平台，但 Mac 版已经是原生的 |
| Avalonia | 跨平台同样用不上 |
| Swift on Windows | Mac 版核心 38 个文件里有 27 个依赖 macOS 专属接口，界面也用不了 SwiftUI，复用不到多少代码 |

### 仓库与项目结构

- 新建私有仓库 `jiguang-vision-win`。Mac 仓库 `JiGuangYa/jiguang-vision-mac` 克隆到旁边，**只读**，作为行为规格的参考实现。
- 结构对应 Mac 版的 Core / App / CLI / selftest：

```text
jiguang-vision-win/
  src/JiGuangVision.Core/     流水线、预检、分段、验收、续跑（类库，不依赖界面）
  src/jgv/                    命令行工具：check、probe、video-upscale、interpolate、enhance
  src/JiGuangVision.App/      WPF 界面
  tests/JiGuangVision.Tests/  xUnit 单元测试
  scripts/                    setup.ps1、bench.ps1、regression.ps1
  docs/                       PLAN.md（本文）、BENCHMARKS.md、phases/
```

### 外部工具（全部固定版本并校验 SHA-256）

```text
tools/ffmpeg.exe, ffprobe.exe          BtbN FFmpeg-Builds win64-gpl，固定一个发布标签
tools/realesrgan-ncnn-vulkan.exe       第 1–4 阶段用官方 v0.2.5.0；第 5 阶段换自编译版
tools/rife-ncnn-vulkan.exe             官方 20221029
models/realesrgan/*.param, *.bin       与 Mac 版同一批文件，哈希见附录
models/rife-v4.6/flownet.param, .bin
```

- `realesrnet-x4plus` 不在 v0.2.5.0 的压缩包里，要从 v0.2.3.0 的 `realesrgan-ncnn-vulkan-20211212-windows.zip` 中取出。
- 模型文件与平台无关，`setup.ps1` 下载后必须与附录中的哈希一致。
- FFmpeg 的处理方式与 Mac 版相同：以独立进程调用、不链接，发布时附带 GPL 组件的对应源代码和第三方声明。

### 本机数据位置

`%LOCALAPPDATA%\JiGuang Vision\`，存放设置、续跑记录和本机速度校准数据。

## 5. Windows 专属设计要点

这些是 Mac 版没有、最容易踩坑的地方。

1. **选对显卡。** 混合显卡笔记本上，Vulkan 设备 0 常常是核显。启动时解析引擎打印的设备列表（`[0 名称]` 这样的行），默认选 NVIDIA 独显，设置里可以改，并把 `-g` 传给两个引擎。诊断信息里记录实际使用的设备名。
2. **子进程树和取消。**
   - 所有子进程都放进一个 Job Object，设置 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`：主程序崩溃或被强制结束时，子进程一起退出。
   - 取消时，FFmpeg 先往标准输入写 `q`，2 秒内没退出就 `TerminateJobObject`；ncnn 引擎直接终止。
   - 对应 Mac 版 `ProcessRunner.swift` 的“先 SIGTERM、超时再 SIGKILL”。
3. **成品提交不覆盖已有文件。**
   - 暂存目录建在输出目录里（保证同一磁盘），名称如 `.jgv-video-<UUID>`，并设为隐藏。
   - 成品先 `FlushFileBuffers`，再用 `MoveFileExW` 移到最终文件名，**不带** `MOVEFILE_REPLACE_EXISTING`，带 `MOVEFILE_WRITE_THROUGH`。
   - 目标已存在时调用会失败，此时依次尝试 `-2`、`-3` 编号。NTFS 和 exFAT 上都适用。
   - 对应 Mac 版 `DurableFileSystem.swift` 和原子提交逻辑。
4. **路径。**
   - 应用清单开启 `longPathAware`。
   - 帧目录一律使用 ASCII 名称（`%08d.png`）。
   - 启动子进程用 `ProcessStartInfo.ArgumentList`，不要手拼命令行字符串。
   - 测试必须覆盖中文、空格和超过 260 字符的路径。
5. **防睡眠。** 处理期间调用 `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED)`，结束后恢复。
6. **电池提醒。** 开始前用 `GetSystemPowerStatus` 检测，如果正在用电池，提示“笔记本显卡用电池时会大幅降频”，但不阻止开始。
7. **完成提醒。** 用 WPF 的 `TaskbarItemInfo` 显示任务栏进度，完成后调用 `FlashWindowEx`。系统 Toast 通知以后再加。
8. **单实例。** 用命名 Mutex 实现，与 Mac 版禁止多开一致。
9. **磁盘空间。** 用 `GetDiskFreeSpaceEx` 取可用空间；分段预算的公式完全照搬 Mac 版（见第 6 节）。
10. **NVENC 的限制。**
    - H.264 最大宽度 4096，HEVC 最大 8192。例如 1080p 放大 4× 得到 7680×4320，H.264 编不了，只能用 HEVC。
    - 编码前按真实目标尺寸预检；失败时再用 720p 诊断，区分“目标尺寸不支持”和“硬件整体不可用”，然后询问是否本次改用 CPU。
    - 第一版同一时间只开一个编码进程。
11. **安全软件。** 未签名的 exe 第一次运行会被 SmartScreen 警告，自己用可以接受。Defender 实时扫描可能拖慢大量 PNG 读写：第 0 阶段先量一下，是否把工作目录加入排除项由用户自己决定，程序不自动修改。

## 6. 从 Mac 版搬过来的行为

**规格以 Mac 仓库的源码为准**。下表默认引用 `Sources/JiGuangVisionCore/`，其他文件以 `Sources/` 为起点标出目录。Codex 实现每一项时先读对应文件，按其中的数值和边界条件实现；单元测试的期望值也从 Mac 的 `Sources/jgv-selftest/` 里取。

| 行为 | 要点 | Mac 参考 |
|---|---|---|
| 处理前预检 | 拒绝 HDR（smpte2084 / arib-std-b67 / hlg / pq）、BT.2020、高于 8 bit、带字幕轨或检测到的可变帧率，提示制作兼容副本。平均与标称帧率都有效且为正时，`abs(avg - nominal) / max(avg, nominal) > 1%` 判为 VFR | `MediaProcessor+Probe.swift` 的 `videoInputCompatibilityIssue`、`isVariableFrameRate` |
| 时间戳抽检 | 元数据未判为 VFR、预计至少 4 帧且时长为正时，分窗抽检。窗长取 `min(时长, max(3, 4.25 / fps))` 秒（帧率无效时最多 3 秒），首尾及中间三个等距起点相距不足 0.25 秒时去重。若所有窗口都不足 4 个时间戳，拒绝处理。每窗至少有 4 个有限时间戳才按原顺序检查，相邻间隔 ≤ 1 微秒即异常。标称间隔取 `1 / fps`（`probe` 优先用正的平均帧率，否则用标称帧率）。参考间隔优先取有效标称间隔，否则取间隔中位数（排序后取下标 `数量 / 2` 的值，从零计）。中位数与有效标称间隔之差、任一间隔与中位数之差，绝对值超过 `max(1 毫秒, 参考间隔 × 8%)` 即判为 VFR | `MediaProcessor+Probe.swift` 的 `probe`、`sampledVideoHasVariableFrameRate`、`hasVariableFrameTimestamps` |
| 分段计划 | Mac 分段预算默认 6 GB（1 GB = 10⁹ 字节），CLI `--chunk-gb` 和 Core 接受 1–64 GB，GUI 为 2–16 GB。每张 PNG 按对应尺寸的像素数 × 3 × 0.72 字节估算。每源帧计入原帧、超分时的推理帧、补帧前另做缩放时的目标帧，以及补帧时的目标帧 × 补帧倍率。8 帧估算超过可用空间的 80% 就报错。按 `min(用户上限, 可用空间 × 65%)` 除以每源帧字节数向下取整，计划段长限制在 8–600 源帧。8 帧保底可能超过用户上限。源帧数优先取报告值，否则用时长 × 帧率。段数为 `max(1, ceil((源帧数 - 0.5) / 计划段长))`。尾段开放，读到流末，可能不足 8 帧，低估时也可能超过 600 帧或预算 | `MediaProcessor+Video.swift` 的 `makeChunkPlan`、`videoChunkFrameCount`、`videoSourceFrameEstimate`、`videoChunkCount`、`videoChunkFrameRange`，`Models.swift` 的 `validationIssue`，`jgv-cli/main.swift` 的 `parseOptions`，`JiGuangVisionMac/WorkspaceInspector.swift` 的 `videoSection` |
| 按帧精确切段 | 用 `-copyts` 保留时间戳，`trim` 的切点为 `视频起点 + (从零计的帧号 - 0.5) / fps`。首段不限起点，尾段不限终点 | `MediaProcessor+Video.swift` 的 `videoChunkBoundaryTime`、`videoChunkExtractionArguments` |
| 中间帧 | FFmpeg 写 PNG 用 `-compression_level 1`。每段编码成功后立即尝试删除该段临时帧，清理失败时记录警告，任务结束时再尝试清理 | `MediaProcessor.swift` 的 `intermediatePNGCompressionLevel`、`MediaProcessor+Video.swift` 的 `processVideo` |
| Real-ESRGAN | 自动分块按 0 → 128 → 64 → 32 尝试，物理内存 ≤ 8 GiB 时从 128 开始。仅在进程失败且检测到内存分配错误时重试（关键词照搬，命中时即使退出码为 0 也按失败处理），重试前清理暂存输出，手动分块只试指定值。推理与目标倍率不同时用 Lanczos 缩放，有补帧则在 RIFE 前另写 PNG，否则在编码时缩放 | `MediaProcessor+RealESRGAN.swift` 的 `realESRGANTileSizes`、`isRealESRGANMemoryFailure`、`runRealESRGAN`，`MediaProcessor+Video.swift` 的 `processVideo`，`MediaProcessor+Encoding.swift` 的 `resizesVideoFramesBeforeEncoding`、`videoEncodeFilter`，`FaithfulImageScheduling.swift` 的 `resizeFilter` |
| RIFE 跨段连续 | 下一段前置上一段最后一张处理帧作为上下文，按含上下文的帧数 × 倍率生成。非最终段丢掉末尾 `倍率` 帧填充，总帧数为源帧数 × 倍率 | `MediaProcessor+Video.swift` 的 `interpolationChunkFramePlan`、`processVideo` |
| RIFE 切镜保护 | 先在原始提取帧上检测硬切，含跨段帧对。32×32 样本中，像素 RGB 平均绝对差 ≥ 0.20 算变化。全图平均差 ≥ 0.34 且变化比例 ≥ 70%，或平均差 ≥ 0.18、变化比例 ≥ 65% 且直方图距离 ≥ 0.20 时判为硬切。RIFE 推理并核对生成帧数后，用切点前一张 RIFE 输入帧替换跨镜的 `倍率 - 1` 张中间帧，保留两端源帧，再裁掉非最终段的尾部填充 | `MediaProcessor+Video.swift` 的 `interpolationSceneSignature`、`interpolationSceneCutPairPositions`、`isInterpolationSceneCut`、`processVideo`、`replaceInterpolationFramesAtSceneCuts` |
| 帧数核对 | 提取帧数必须为正，非尾段须等于计划值，尾段只在源片明确报告帧数时核对累计总数。超分、独立缩放、RIFE 生成与裁尾后逐次核对 PNG 数。每段按送入编码的帧数累加成品期望值，不逐段探测编码后的帧数 | `MediaProcessor+Video.swift` 的 `videoChunkExtractionIssue`、`countFrames`、`processVideo` |
| 编码质量三档 | CPU：x264 CRF 23 / 18 / 14，x265 CRF 28 / 22 / 17。NVENC 先用 `-rc vbr -cq` 加同样数值作为起点，第 2 阶段用测试素材校准，使码率接近 CPU 档位 | `MediaProcessor+Encoding.swift` 的 `VideoEncoder.arguments` |
| 封装 | 逐轨复制 aac / alac / ac3 / eac3 / mp3，其他转 AAC。仅当有音轨且 `视频起点 - 容器起点 > 0.0005 秒` 时，用 `-itsoffset` 延后视频，`-t` 取 `偏移 + 总输出帧数 / 目标帧率`。仅开启“保留媒体元数据与章节”时显式映射来源元数据和章节。有音轨或开启该选项就需封装。单段跳过合并，按需封装。多段在一次 FFmpeg 中合并并按需封装 | `MediaProcessor+Video.swift` 的 `processVideo`、`videoMuxArguments`、`muxVideoStartOffset`，`MediaProcessor+VideoAudit.swift` 的 `audioMuxPlan` |
| 成品验收 | 独立用 FFprobe 检查。目标宽高各向下取偶数（至少 2），帧率容差 `max(0.01, 目标 fps × 0.1%)`，视频相对原片的时长容差 `max(0.5, 2 / max(1, 目标 fps))` 秒。仅成品明确报告帧数时比较总数，允许 ±1 帧。文件大小与帧数都须为正 | `MediaProcessor+VideoAudit.swift` 的 `validateVideoOutput` |
| 音轨验收 | 核对数量和逐轨编码。音轨相对视频的起点偏移前后最多相差 0.25 秒。输入、输出音轨时长都为正才比较时长。以成品容器起点为零，`cutoff = 成品视频偏移 + 成品视频时长`，`start = max(0, 成品音轨起点 - 成品容器起点)`。期望为 `min(输入音轨时长, max(0, cutoff - start))`。仅当输入音轨时长由容器或视频时长估算时，也接受 `min(输入音轨时长, 成品视频时长)`。任一适用期望满足 `误差 ≤ max(0.35 秒, 该期望 × 1%)` 即可 | `MediaProcessor+VideoAudit.swift` 的 `audioCodecIssue`、`audioTimelineIssue`，`MediaProcessor+Probe.swift` 的 `probe` |
| 交替黑帧与冻结 | 首窗取前 16 帧的亮度，至少有 6 个样本才检查交替黑帧。按奇偶分组，一组至少 80% 的帧亮度 ≤ 18.5，另一组至少 80% 的帧亮度 ≥ 24 即拦截。按原片与成品较短时长取最多 3 秒的窗口，≤ 3 秒取一窗，超过 3 秒至 12 秒取首尾，更长在可用起点范围内按四等分取五窗，起点相差 ≤ 0.01 秒去重。通常一次 FFmpeg 扫成品（`freezedetect n=-50dB d=1`），多窗冻结事件缺少窗口标识时（如 FFmpeg 7）回退逐窗检测。仅成品窗内最长冻结 ≥ 1.25 秒才对照原片同窗，`成品最长冻结 - 原片最长冻结 > 0.75 秒` 才拦截 | `MediaProcessor+VideoAudit.swift` 的 `hasAlternatingBlackPattern`、`temporalSampleStarts`、`analyzeTemporalWindows`、`freezeEventsNeedPerWindowAnalysis`、`validateTemporalContinuity` |
| 进度 | FFmpeg 用 `-progress pipe:1 -nostats`，按帧数或已处理时长计算。Real-ESRGAN 按已保存张数加当前图片百分比折算，每次保存完成都转发。RIFE 统计每段的 `done` 行数，除以裁尾前的计划生成帧数，也接受工具输出的百分比。普通进度约每 1 个百分点合并一次，结束可提前更新 | `FFmpegProgressParser.swift` 的 `progressFraction`，`MediaProcessor+ToolOutput.swift` 的 `RealESRGANProgressTracker`、`RealESRGANProgressReporter`，`MediaProcessor+Video.swift` 的 `rifeProgressForwarder` |
| 剩余时间 | Mac 界面只在处理前估算视频 AI 超分耗时，最多看队列前 500 个文件。按模型、推理倍率与 TTA 优先用本机实测秒数 / 输入百万像素，无记录时用参考值。跳过数值异常的视频，无法安全汇总时不显示估时。元数据按 URL 缓存，同路径替换文件后估时可能沿用旧值。各阶段实时剩余时间需在 Windows 版另行实现 | `JiGuangVisionMac/AppModel+VideoEstimate.swift` 的 `refreshVideoUpscaleEstimate`，`VideoUpscaleEstimate.swift` 的 `workload`、`summary` |
| 输出命名 | 例如 `名称-AI-2x.mp4`、`名称-RIFE-2xFPS.mp4`、`名称-AI-2x-RIFE-2xFPS.mp4`。同名在扩展名前加 `-2`、`-3` 等，提交时再处理占名冲突 | `MediaProcessor+Video.swift` 的 `processVideo`，`MediaProcessor.swift` 的 `uniqueOutputURL`，`ProcessingRecovery.swift` 的 `AtomicOutputCommitter.commit` |
| 批量 | 单文件错误记为失败后继续。全局参数或工具预检失败、取消、拒绝 CPU 回退、恢复检查点写入失败会中止整批。正常结束从队列移除成功项。当前队列全是可重试失败项且未锁定续跑时，主按钮显示“仅重试失败 N 项”。单独重试只取仍在队列中的失败项，未参与和再次失败的素材按原顺序保留 | `MediaProcessor.swift` 的 `processBatch`、`processBatchIndividually`，`Models.swift` 的 `requiresBatchAbort`，`QueueStatePlanning.swift` 的 `FailedRetryPlan`，`JiGuangVisionMac/AppModel+Processing.swift` 的 `retryPlan`、`finishProcessingQueue`，`JiGuangVisionMac/AppModel.swift` 的 `isRetryingFailedQueue`、`startActionTitle` |
| 续跑 | 原子写入基线 JSON，逐行追加 JSONL 日志。第一版只做到文件级，已记录完成的文件跳过，未完成的从头开始。成品改名和登记完成分两步，中间强退可能重做并产生编号副本 | `ProcessingRecovery.swift` 的 `ProcessingSessionStore`、`AtomicOutputCommitter.commit`，`MediaProcessor.swift` 的 `commitValidatedOutput` |

## 7. 阶段划分

每个阶段开始前，先在 Windows 会话里由 Claude 把本节对应的一行展开成完整的 Codex 任务说明，存为 `docs/phases/phase-N-*.md`，格式参考 Mac 仓库的 `docs/wallpaper-merge/`。

| # | 分支 | 内容 | 验收 |
|---|---|---|---|
| 0 | — | 第 2 节的实测 | `docs/BENCHMARKS.md` 记录结果，并按判定表做出决定 |
| 1 | `agent/skeleton-toolchain` | 解决方案骨架；`setup.ps1` 下载并校验工具和模型；工具定位；显卡枚举与选择；带 Job Object 的进程运行器（取消、超时、输出只保留末尾 1 MiB）；`jgv check`、`jgv probe` | `jgv check` 列出工具版本和所选显卡；`jgv probe` 对第 6 节的拒绝情形给出正确结论；取消测试后没有残留进程 |
| 2 | `agent/video-pipeline-cli` | 第 6 节的完整流水线放在 Core 里，`jgv video-upscale / interpolate / enhance` 命令可用；`regression.ps1` 使用合成测试素材 | 全部回归用例通过；中文和长路径通过；1 分钟 1080p 实机耗时写入 BENCHMARKS |
| 3 | `agent/wpf-app` | 界面：队列（拖放文件或文件夹）、任务类型、模型、倍率、补帧倍数、编码与质量、输出目录、开始和取消、分阶段进度、剩余时间、日志；任务栏进度、防睡眠、电池提醒、单实例 | 手动走一遍三种任务；处理中关闭窗口时先确认 |
| 4 | `agent/batch-recovery` | 批量故障隔离、只重试失败项、续跑记录、启动时提示恢复、处理中退出时保存续跑点 | 处理中强制结束主程序，重启后只处理剩余文件，暂存目录已清理 |
| 5 | `agent/engine-build` | 用当前版 ncnn 在 Windows 上自编译 `realesrgan-ncnn-vulkan`（打 Mac 仓库的 `patches/realesrgan-modern-ncnn.patch`）；启用照片快速模型；与官方旧版做速度对比，并逐帧对比输出 | 新引擎至少快 15%，且输出与旧版的差异在约定范围内，才替换；否则保留旧版并记录原因 |
| 6 | `agent/packaging` | 自包含发布、便携 zip、版本号来自标签、第三方声明和 GPL 源代码包 | 在一台干净的 Windows 上解压即可运行 |

第 5 阶段之后，再写一份 TensorRT 评估文档。它决定是否把推理从 ncnn 换成 TensorRT 或 ONNX Runtime。这一步可能带来远超 ncnn 的速度，但要转换模型、验证画质一致性，还要重做“帧在内存里传递”的数据通路，工作量远大于前面任何一个阶段。

### 每个阶段的通用验收命令

```powershell
dotnet build -c Release -warnaserror
dotnet test -c Release
.\scripts\regression.ps1    # 从第 2 阶段起
```

## 8. 测试计划

1. **单元测试**：纯函数，包括分段计划、RIFE 帧计划、切镜判定、FFmpeg 进度解析、音频封装计划、输出命名、帧率参数格式化。期望值直接从 Mac 版 `jgv-selftest` 的对应用例搬过来，保证两边行为一致。
2. **媒体回归**：全部用 FFmpeg `lavfi` 生成的合成素材，用例清单照搬 Mac 仓库的 `scripts/regression-test.sh` 和 `scripts/video-chunk-boundary-test.sh`：
   - 双音轨、延迟音轨、AAC 直接复制、AAC 与 FLAC 混合时按需转码
   - Matroska 时码、语言和全局元数据
   - 编码后帧数、音画时长和起点漂移
   - 交替黑帧、新增的长冻结、错误参数拒绝
   - 76 秒 608 帧多分段 RIFE，检查切点处没有重复帧
   - HDR、字幕轨、可变帧率被拒绝
3. **Windows 专项**：
   - 中文、空格、超长路径
   - 输出到 exFAT U 盘
   - 取消后进程树清空
   - 强制结束主程序后子进程随之退出
   - 用电池时出现提醒
   - 混合显卡笔记本选中独显
4. **与 Mac 对照**：同一段素材、同一模型，在 Mac 和 Windows 上各处理一次，逐帧计算 PSNR 并记录。ncnn 在不同显卡上的浮点结果不会逐字节相同，但应该非常接近。

## 9. 风险

| 风险 | 应对 |
|---|---|
| 官方 Windows 引擎用的是 2022 年的旧 ncnn，可能用不上张量核心，提速不如预期 | 第 0 阶段先量；第 5 阶段自编译新版；仍不够快再评估 TensorRT |
| 笔记本功耗墙和散热导致长任务降频 | 长任务测试时记录 `nvidia-smi` 的频率和功耗；剩余时间以本机实测为准 |
| 8 GB 显存在 4K 大帧上不够 | 沿用显存不足时自动缩小分块的重试 |
| 两套代码长期分叉 | 行为规格以 Mac 为准；以后改 Mac 的流水线行为时，在本文末尾登记是否需要同步到 Windows |
| GPL FFmpeg 的分发义务 | 与 Mac 相同：独立进程调用，并随发布提供源代码 |
| 未签名导致 SmartScreen 警告 | 自己用可以接受；要发给别人前再购买代码签名证书 |

## 10. 在 Windows 上怎么接着做

1. 安装 Git、GitHub CLI（`gh`）、.NET 10 SDK、Claude Code 和 Codex CLI，并更新 NVIDIA 驱动。第 5 阶段才需要 Visual Studio 2022 的 C++ 生成工具和 Vulkan SDK。
2. 克隆 Mac 仓库作为只读参考：`gh repo clone JiGuangYa/jiguang-vision-mac`。
3. 先做第 0 阶段，把结果交给 Claude 判断。
4. 达标后新建私有仓库 `jiguang-vision-win`，把本文放到 `docs/PLAN.md`，再按第 7 节逐阶段推进。

## 11. 待你决定

1. 名称和图标是否沿用 JiGuang Vision？
2. 只给自己用，还是要发给别人？这决定代码签名、安装器和自动更新排在什么时候做。
3. 是否需要支持 AMD 或 Intel 显卡？

## 附录：模型文件 SHA-256

来源是 Mac 版 `vendor/models`，2026-11-24 计算。

| 文件 | SHA-256 |
|---|---|
| `realesrgan/realesr-animevideov3-x2.bin` | `548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d` |
| `realesrgan/realesr-animevideov3-x2.param` | `b88ff4f00ebf019a7fdac17fdd45a7fd3665d37509efc5baf2e4da2e24420a04` |
| `realesrgan/realesr-animevideov3-x3.bin` | `548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d` |
| `realesrgan/realesr-animevideov3-x3.param` | `d1a5755008791d09b57e3425fc9dd0bd26b00fdf79c606210bc0e693f8230881` |
| `realesrgan/realesr-animevideov3-x4.bin` | `548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d` |
| `realesrgan/realesr-animevideov3-x4.param` | `850a248e7c14c27e5bd8cf7265113a9441036a7db63963bb8aa5169d788a435e` |
| `realesrgan/realesrgan-x4plus.bin` | `713ee713b0353afaa27976f0563a64a5043bd70b9bd8936c2e26e25ebcdbcddf` |
| `realesrgan/realesrgan-x4plus.param` | `35330ececcea33b6c397a72548e788d5d53becee4734c50b7fada36e89f10a86` |
| `realesrgan/realesrnet-x4plus.bin` | `26bccfcc82d9e8260c0c6b0dffb34ab297982740882d1f33c6d423f70b562c40` |
| `realesrgan/realesrnet-x4plus.param` | `35330ececcea33b6c397a72548e788d5d53becee4734c50b7fada36e89f10a86` |
| `realesrgan/realesrgan-x4plus-anime.bin` | `fe01c269cfd10cdef8e018ab66ebe750cf79c7af4d1f9c16c737e1295229bacc` |
| `realesrgan/realesrgan-x4plus-anime.param` | `2b8fb6e0ae4d2d85704ca08c119a2f5ea40add4f2ecd512eb7f4cd44b6127ed4` |
| `realesrgan/realesrgan-x2plus.bin`（第 5 阶段） | `6fb1c4138f2fe971f981cb8e702b2e0a5d446bdf8e32cc09eea15c411f75f6d9` |
| `realesrgan/realesrgan-x2plus.param`（第 5 阶段） | `536ebe27c91c4c029711b5d165fd73015c1e7637824676481f5fa3d461e1519e` |
| `realesrgan/realesr-general-wdn-x4v3.bin`（第 5 阶段） | `e1a48f579154b22e556a0e0d328c6525cac4e9887f964ec72eb9c8a821ea1231` |
| `realesrgan/realesr-general-wdn-x4v3.param`（第 5 阶段） | `a75bce9a2cab3629e2d75da7b65bf0367281b805239e6030b73514f44ed7efb1` |
| `rife-v4.6/flownet.bin` | `f334ed2260149ce0188a6dcf049844e8b0cdd912e01cbcfb63553157d2508958` |
| `rife-v4.6/flownet.param` | `724569596bcd1e7b9fa50455c604777ebed99746d2ef40aa86e31b5725f1053c` |

第 5 阶段的两个照片快速模型来自 Mac 仓库的私有 `model-assets-v1` Release，需要 `gh` 已登录且有读取权限。
