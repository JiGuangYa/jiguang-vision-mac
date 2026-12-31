# JiGuang Vision

**JiGuang Vision** 是由 **JiGuang** 开发的原生 macOS 本地 AI 影像增强工作室，提供四类核心任务：

- 图片超分
- 视频超分
- 视频补帧与慢动作（RIFE 或 macOS 系统引擎）
- 先超分、再补帧

应用使用原生 SwiftUI 界面：内置全部 9 个忠实超分模型采用原生 Core ML（FP16 `MLProgram`）进程内直跑 Apple Neural Engine 与 Metal GPU，不依赖 Python；用户自行导入的第三方 ncnn 模型和 RIFE 4.6 补帧通过 ncnn Vulkan / MoltenVK 执行，系统补帧调用 Apple VideoToolbox；视频解码、硬件编码和音轨处理由 FFmpeg 完成。图片任务还提供独立的实验性 VOSR 0.5B 生成式重绘引擎，使用原生 Core ML/Metal 离线执行。应用从自托管更新源下载更新，通过 Ed25519 与 macOS 代码签名双重验证。

产品代码、界面与处理工作流独立维护；Real-ESRGAN、RIFE、VOSR、FFmpeg 等第三方组件按各自许可证使用，详见版权声明。

## 一键准备并安装

要求：macOS 13 或更高版本、Apple Silicon Mac，已安装 Xcode 16 或更高版本的 Command Line Tools（项目使用 Swift 6 语言模式）。当前 Real-ESRGAN 后端为 arm64 原生构建，暂不宣称支持 Intel Mac。部署目标仍为 macOS 13，当前以本机验证为准。CI 已停用，保留的配置覆盖 macOS 14、15 和 26，macOS 13 上的兼容性未经 CI 验证。

```bash
./scripts/setup-macos.sh --install
```

脚本会：

1. 检查 FFmpeg，缺少时通过 Homebrew 安装，并在发布包中打包 FFmpeg、FFprobe 及所需动态库；
2. 下载 Real-ESRGAN 模型，并用当前版 ncnn/MoltenVK 构建原生 arm64 后端（兼容 M5 与 macOS 26）；
3. 只下载 RIFE 4.6 所需的通用二进制和模型，跳过压缩包中约 400 MB 的旧模型；
4. 校验所有 AI 二进制和模型的 SHA-256；照片快速模型从本仓库 `model-assets-v1` Release 获取，私有仓库优先使用 `GH_TOKEN`，未设置时尝试本机已登录的 `gh` 读取资产；下载失败时可用 `uv` 和 `ncnnoptimize` 从官方权重转换，并复核固定产物哈希；
5. 构建自包含的应用和 ZIP 发布包、临时签名，并安装 `JiGuang Vision.app` 到 `/Applications`。最终用户运行应用不需要 Homebrew。

默认应用包不内置 681 MB 的生成式模型。要使用“生成式重绘（实验）”，可从应用的“本机环境”打开 [GitHub 最新 Release](https://github.com/JiGuangYa/jiguang-vision-mac/releases/latest)，下载 `JiGuang-VOSR-CoreML.zip`，再点击“安装 VOSR 模型包…”选择该 ZIP，不需要打开终端。模型包跨版本通用，无需与应用版本一致。

应用会跟随选中的安装源符号链接，拒绝模型包内部的符号链接、路径穿越和异常体积，逐个核对 16 个 Core ML 图与权重的大小及 SHA-256，安装后再次复核，并在替换旧模型时保留带时间戳的安全备份。GUI 与 CLI 共用目标锁，通过内核原子交换替换旧模型。复制与提交前的校验可以取消，进入交换后会完成复核，复核失败时尝试原子回滚。若交换后崩溃，下次安装会根据持久化标记继续归档旧模型。若新模型已通过校验，但备份目录写入磁盘失败并回滚，提示会说明旧模型已恢复，并列出新模型保留路径。若极端故障令回滚也失败，界面和 CLI 会明确显示警告及实际生效的模型状态。

命令行环境也可调用完全相同的安装器：

```bash
.build/release/jgv-cli install-generative-models /path/to/JiGuang-VOSR-CoreML.zip
```

模型最终安装到 `~/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml`。为兼容既有模型、设置和任务恢复记录，当前版本继续沿用这个内部数据目录；界面和应用包名称已统一为 JiGuang Vision。模型来源、转换说明和使用限制都随模型包提供；`scripts/install-generative-models.sh` 仍作为开发环境的兼容入口保留。

应用、CLI 和安装脚本都在安装成功或确认已安装后才清理旧备份。优先保留本次新建的备份，否则保留时间戳最新的一份。安装源、正式模型目录、本次归档的旧链接及沿途符号链接和解析目标依赖的备份也会保留。路径无法解析时跳过清理，安装失败或取消不会修剪备份。

工具查找本身只读。只有正式应用启动并取得实例锁后才会在新目录不存在、旧模型完整时尝试迁移 VOSR 模型。命令行仍可直接使用旧目录。

## 自动更新

打包后的应用在启动 5 秒后检查一次 `https://apps.jiguang.fun/updates/vision/update.json`，之后每 4 小时检查一次。也可以从“JiGuang Vision → 检查更新…”或工具栏的“更多 → 检查更新…”手动检查，已有更新时会直接打开更新窗口。检查只获取清单，自动检查失败时不打扰你。

1. **查看更新内容。** 发现符合当前 macOS 要求、构建号高于当前应用和已有暂存包的新版本时，“软件更新”窗口会显示版本变化、包大小和更新要点。点“稍后”后，本次运行不再自动弹出同一版本。点“跳过此版本”后，下次启动也会跳过它，手动检查仍可查看。
2. **确认下载。** 只有点“立即更新”后才下载更新包。窗口实时显示已下载大小和百分比，取得有效样本后显示速度和预计剩余时间，随后显示校验与解压进度。可随时取消或选择“后台下载”。遇到可重试的网络错误时，依次等待 5、15、45 秒，优先断点续传，没有续传数据时重新下载，合计最多尝试 4 次。失败后可以手动重试。
3. **重启并更新。** 校验完成后，即使在后台下载，更新窗口也会再次显示。点“重启并更新”即可安装并自动重新打开应用。处理任务、生成预览、安装模型、扫描或清理恢复记录时，请先等待任务结束。点“稍后”后，能免密安装的更新会在正常退出时通过原子交换安装。应用或所在目录不可直接写入、或应用属于 root 时，需点“重启并更新”并输入管理员密码，取消密码提示会返回就绪状态。

关闭更新窗口后，可从工作区顶部的横幅查看更新、查看下载进度或重启安装。全屏对比时隐藏横幅。点“×”只隐藏提示，不影响已就绪更新的退出安装。

更新包暂存在 `~/Library/Caches/com.jiguang.visionmac/Updates`。解压前校验 ZIP 长度与内置公钥的 Ed25519 签名，解压后校验唯一顶层应用、bundle ID、构建号和全部架构及嵌套代码的严格签名。当前应用有 Team ID 时，新包还必须属于同一团队。ad-hoc 签名没有 Team ID，仍须通过其他全部校验。解压与校验在后台执行，启用更新的实例启动时会尝试清理上次暂存包，允许原地更新时也会清理残留交换包。

安装前会重新读取原位置应用的标识和 build。只有标识一致、build 有效且低于暂存版本时才替换。原应用已移走、信息不符或已安装同一或更高 build 时，退出时会静默跳过，手动重启更新会说明原因。跳过时不动目标应用和暂存包。手动安装失败后，暂存包仍在原处时可以直接重试安装，已被移走时可以重新下载。

从只读卷或 Gatekeeper 的 AppTranslocation 目录运行时不更新，需先移到“应用程序”。裸 `swift run`、设置了 `JGV_UI_SMOKE_TEST_ROOT` 的界面测试，以及 `JGV_DISABLE_UPDATES=1` 的进程完全禁用检查、下载与安装。运行时验证脚本会显式设置后者。

测试入口是启动参数 `-UpdateFeedURL <url>`，仅从 UserDefaults 参数域读取；接受 HTTPS，或 `localhost` / `127.0.0.1` 的 HTTP 地址。测试源仍须使用真实更新密钥签名。相关代码和脚本：

- `Sources/JiGuangVisionCore/UpdateManifest.swift`、`UpdateWorkflow.swift`、`UpdateDownloadPolicy.swift` 和 `UpdateInstaller.swift` 负责清单解析、提示决策、下载策略、验签、暂存校验与替换。
- `Sources/JiGuangVisionMac/UpdateController.swift` 和 `UpdateDownloadDelegate.swift` 管理更新流程与下载。`UpdateWindow.swift` 和 `UpdateBanner.swift` 显示窗口与横幅，`JiGuangVisionMacApp.swift` 和 `ContentView.swift` 接入菜单与退出安装。
- `Sources/jgv-selftest/UpdateSelfTests.swift`：更新自检。
- `scripts/update-signing.swift`、`publish-update.sh`、`release-version.sh`：密钥、发布和版本生成。

## 发布更新

```bash
# 先更新 CHANGELOG.md 并提交，确认已跟踪文件干净，再为 HEAD 创建标签。
git tag vX.Y.Z
./scripts/build-app.sh
./scripts/publish-update.sh [release-notes.txt]
```

`build-app.sh` 在 `dist/` 里同时生成 `JiGuang-Vision.zip` 和安装用的 `JiGuang-Vision.dmg`。GitHub Release 附上 `.dmg`、`.zip`、`SHA256SUMS.txt`、第三方源代码包和模型包。

版本号由 `scripts/release-version.sh` 选取 HEAD 可追溯的最高 `vX.Y.Z` 标签，build 是 `git rev-list --count HEAD`；可用 `APP_VERSION` / `APP_BUILD` 覆盖，脚本会验证三段式版本和正整数构建号。`build-app.sh` 将两者写入成品 Info.plist，源模板不保存版本值。

发布前可用 `UPDATE_SSH_TARGET` 覆盖默认服务器 `root@apps.jiguang.fun`。`UPDATE_REMOTE_DIR` 与 `UPDATE_FEED_URL` 必须同时设置或同时省略。默认的正式目录 `/var/www/updates/vision` 和正式清单 `https://apps.jiguang.fun/updates/vision/update.json` 只能配对使用。测试源两项都要改，远程目录末级名称必须与 URL 中 `update.json` 的父目录名一致。

发布脚本在读取签名密钥和联网前核对更新源、`dist/JiGuang Vision.app` 与 `dist/JiGuang-Vision.zip` 内应用的版本和 build、解压后应用的严格代码签名。`v<版本>` 标签必须指向 HEAD，已跟踪文件不能有已暂存或未暂存的修改。随后核对钥匙串公钥，读取线上清单。只有 HTTP 404 视为尚未发布，HTTP 200 时须确认新 build 更大，签名上传前将旧清单原样备份到 `dist/update-backups/update-<build>-<UTC>.json`（使用旧 build）。其他状态或备份失败都会中止。读取密钥前还会只读挂载 `dist/JiGuang-Vision.dmg`，检查签名并逐文件对比其中的应用与 ZIP 里的应用。脚本签名 ZIP，上传 `JiGuang-Vision-<version>-<build>.zip` 和临时磁盘映像，核对磁盘映像的 SHA-256 后再上传临时清单。它先把映像改名为网站下载按钮指向的 `JiGuang-Vision.dmg`，再原子替换 `update.json`，最后核对服务端 build、ZIP 内容以及磁盘映像的 SHA-256 和 `Content-Length`。正式发行仍应先按需要完成 Developer ID 签名与公证，并保留匹配的 app/ZIP。第三方源代码及可选模型包继续单独分发。

签名密钥已在发布用的 Mac 上创建，公钥写在 `UpdateConfiguration.publicKey`。换电脑时，从 1Password 恢复“JiGuang Vision update signing”这条登录钥匙串条目，再用 `swift scripts/update-signing.swift public-key` 核对公钥。不要重新运行 `create-key`，否则新密钥和已安装的副本不匹配。`public-key` 与 `sign <file>` 找不到密钥会报错，绝不自动生成。

### 安装磁盘映像

`scripts/make-dmg.sh <应用.app> <输出.dmg>` 把已签名的应用原样放进压缩磁盘映像，加上 Applications 链接和《安装说明.rtf》，窗口里是应用、箭头和 Applications 文件夹，背景提示把应用拖过去。《安装说明》由 `packaging/dmg/install-guide.html` 生成，带上应用的版本、build 和最低 macOS，写明安装、首次打开时在“隐私与安全性”里点“仍要打开”、自动更新和卸载（中英文）。脚本最后只读挂载成品，复核应用的 build 与签名、链接、说明和窗口布局；不需要访达，也不联网。

窗口布局在 `packaging/dmg/`：`layout.json` 是窗口大小、图标大小和位置；`background.tiff`（1× 与 2×）和 `DS_Store`（复制进每个磁盘映像的访达布局文件）由它生成。只有改了应用名称、背景或 `layout.json` 时才需要重新生成，然后在访达里打开新做的磁盘映像，分别看浅色和深色外观，再提交：

```bash
./scripts/dmg-layout.sh "dist/JiGuang Vision.app"
```

背景图片的引用只能由访达生成，所以这一步会挂载临时映像让访达设置一次背景（第一次会请求控制访达的权限）；其余部分由 `scripts/dmg-ds-store.py` 按 `layout.json` 写出，不受录制所用 Mac 的访达设置影响。

**签名密钥必须备份到 1Password。** 私钥只保存在本机登录钥匙串，位置为“钥匙串访问 → 登录 → JiGuang Vision update signing”；脚本不打印私钥、不写私钥文件。密钥丢失后，已安装副本再也收不到可验证的更新，只能逐台手动重装。第一个带新更新机制的版本也需要在每台 Mac 上手动安装一次。

## 使用

1. 打开“应用程序”中的 JiGuang Vision。
2. 选择任务，拖入图片或视频，也可以扫描文件夹；多文件拖放会保持原始顺序并一次更新队列，文件夹会在可取消的后台任务中递归扫描，不会阻塞界面。Finder 中多选素材后使用“打开方式”或右键“服务”里的“用 JiGuang Vision 处理”同样会一次加入完整队列。也可以直接粘贴：拷贝的文件和文件夹加入队列，拷贝的图片先存为“图片/JiGuang Vision”中的 PNG 再加入。
3. 选择模型、倍率、补帧方式和输出目录。模型菜单会先列内置模型，随后列出导入的 ncnn 模型。导入前会检查 `.param` 图、成对的 `.bin`、实际推理输出和 SHA-256；原文件不会被修改。第三方模型请先确认授权条款。

命令行也可以管理模型。`jgv-cli models list` 列出已导入模型，`jgv-cli models import <.param/.bin/文件夹> [--replace]` 验证后原子导入，`jgv-cli models remove <名称>` 将模型移到废纸篓。处理时使用 `--model custom:<名称>`，1× 模型支持目标 1×，缺失或被改动的模型会在任务开始前报错并要求重新导入。
4. 点击“应用设置后开始”。

### 队列、预设和重跑

拖入同时含有图片和视频的文件夹时，两类素材分别进入对应的队列。切换任务类型可查看另一组。用 ⌘ 或 ⇧ 多选，从“已选”菜单锁定预设、解除锁定、重置失败状态或移除选中项。锁定时保存当时的预设值，日后改名或删除该预设不会改变队列中的配方。运行中只能编辑尚未开始的素材。混用预设时，处理前不套用全局参数的整批估时。

| 快捷键 | 在主窗口的操作 |
| --- | --- |
| ⌘O | 添加文件 |
| ⌘⇧O | 扫描文件夹 |
| ⌘↩ | 开始处理 |
| ⌘. | 取消处理 |
| ⌘⇧R | 重试仍在队列里的失败项 |
| 空格 | 打开当前结果对比。没有成品时尝试局部预览 |

在“处理详情”中打开“批次质检”，按成功、失败和未完成筛选，查看失败原因、实际耗时和输入输出体积。多区间视频按成品列出，原片大小只统计一次。清单支持 CSV 和 JSON，包含真实的素材路径和失败详情，分享前请检查内容。两种重跑方式有不同用途。

- **仅重试失败项**保留单项预设。在质检窗口内，这个操作只针对当前报告里的失败项。
- **换参数重跑选中项**先返回工作台，修改参数后再启动。选中项改用当前设置，其他排队素材和预设锁保持不变。已有同名成品会保留。

自定义预设可导出为 `.jgvpreset`，也可以拖回工作台导入。导入时检查格式版本与参数，同名时可另存。输出目录、命名规则、手工保护框和逐文件视频区间都不会随预设带到另一台 Mac。在“历史记录”中可查看最近 50 个队列成品的实际参数、耗时与尺寸，在访达中定位，或复用其参数。历史清单保存在本机，清空历史不会删除成品。试做和预览不写入历史。

### 监视文件夹

1. 在“设置 → 自动化”打开“监视文件夹”，选择本机输入目录、预设和输出目录。默认关闭。启用时，目录内已有且尚未处理的合格素材也会被扫描。
2. 点击“保存并启用”。文件在连续扫描中保持稳定且可读后，应用在空闲时将它送入队列。手动队列、暂停、预览和待恢复任务优先。建议先写到临时文件，写完后再改成正式文件名。
3. 查看状态和成品。输出目录可以在输入目录内，扫描会跳过该子目录、隐藏文件、链接和已登记的成品。不要把输入输出设为同一目录，也不要将输入放到输出目录下。遇到中断先处理恢复卡片，核对成品后可选“重新检查未完成素材”。

监视随应用运行。停用后不再扫描，已提交的任务可在队列中取消。监视使用单独配置的输出目录和预设，重新打开应用后仍会检查文件身份。外置盘、目录或访问权限变化时，请重新选择对应目录。

### 选择模型和校准估时

在“本机环境”点击“本机性能测试”（⌥⌘B），或运行 `jgv-cli benchmark`。测试用本机生成的画面测量内置 Core ML 超分模型和可用的补帧引擎。成功后会刷新本机的估时数据，取消测试会保留上一次有效记录。`benchmark --show` 可读回最近一份报告。MP/s 按输入像素计算，FPS 按输出画面计算。源片编码、输出格式、内存压力和同时运行的应用都会影响最终时间。

空闲时应用预热选中的内置模型，切换模型或开始处理会取消过时的预热，内存压力下释放缓存。保留最多两个模型。若希望在其他应用中工作，可在“设置 → 后台处理”打开菜单栏进度或低打扰与节能模式。菜单栏能显示进度和预计剩余时间、暂停、继续或返回主窗口。节能设置从下一批生效，降低优先级并收紧并发上限，可能延长处理时间。

### 照片调整与相机原片

相机原图可直接拖入或加入文件夹扫描。支持 DNG、NEF、CR3、ARW、RAF、ORF、RW2，具体机型和压缩方式取决于当前 macOS 的 RAW 解码器。应用显影传感器主图，生成高位深工作图，不用嵌入缩略图代替成品。若系统无法读取，请先用相机软件导出 16 位 TIFF。

忠实超分的静态照片可在推理前做轻度或标准降噪与去块，输出前再按需锐化、加入自然微颗粒。这些选项默认关闭。同一成品尺寸与种子可复现颗粒分布。画幅可选自由或固定比例，选择居中或指定焦点后，先裁切再缩放。该功能与“适配显示器”二选一。

“自动保护人脸”和“自动保护文字”在本机运行。保护区域内使用原图插值，边缘羽化可调 0–64 个输出像素。自动检测可能漏掉小字或侧脸，可手动补框、选中删除、撤销或重做。原图改变后需要重新框选。

### 视频审片与画面处理

在视频超分或增强任务中，定位到时间轴上的参考帧，展开“视频帧局部对比”。左右两侧可以分别选择模型或清理参数，再将合适的一侧用于正式处理。预览只说明这块画面的处理效果。要检查运动与编码效果，请用试做。

可自动检测黑边，也可以指定处理画面的上、右、下、左边距或居中画幅。自动检测无法确定时保留原画面。显式旋转以原始像素为准，单独水平或垂直翻转也会覆盖来源方向。处理前请核对预览和尺寸。

### 工作台与处理设置

工作台中央显示当前浏览素材；点击队列或使用方向键切换预览不会改变批处理顺序。图片和视频分别记住本次使用中的浏览位置，往返切换任务类型后会回到各自的素材。队列分隔条可拖动或用上下方向键调整；小窗口展开处理详情时会临时收缩队列，收起详情后恢复之前的高度。设置可用工具栏按钮或 ⌥⌘I 打开，预览读取失败可在画布中重新加载，文件不会因此从队列移除。

源文件在其他软件中编辑或替换后，可用预览标题栏的重新加载按钮更新画布和当前缩略图，也可以切换到其他素材后返回。加载时会重新核对文件身份与时间；文件正在保存或暂时缺失时会显示重试提示，不使用旧缓存冒充当前内容。此操作只更新显示，不修改源文件、处理顺序或已锁定的续跑配置。

默认在素材旁创建 `JiGuang Vision Output`。扫描整个文件夹时会自动跳过当前输出目录、旧版 `SnowLeopard Output`，以及位于扫描树内的自定义输出目录，避免把软件自己的结果再次加入队列并重复放大。更改输出目录会取消正在进行的扫描。选定新的自定义目录时，图片和视频队列都会移除从该目录扫描到的素材，手动添加的文件保留。

设置顶部的“预设”可一次套用一组参数，支持撤销。自定义预设库位于 `~/Library/Application Support/JiGuang Vision Mac/presets.json`。

“输出”设置里可以填写命名模板，支持 `{name}` `{model}` `{scale}` `{width}` `{height}` `{date}` `{time}` `{mode}` `{fps}`，日期和时间取开始处理的时刻，其他写法按原样保留；路径分隔符和控制字符会替换为 `-`，同名文件自动编号，留空使用默认命名。选定自定义输出目录后可打开“保留文件夹结构”，成品会放在以被扫描文件夹命名的目录下，并重建其中的子文件夹；同名的多个文件夹会自动编号。“保留原文件日期”把原文件的创建和修改日期写到成品上，写入失败只记日志，不影响成品。

补帧可选两种引擎。RIFE 是默认引擎，支持 2x 和 4x；系统引擎使用 macOS 15.4 及以后版本的 VideoToolbox，不需要模型，还支持任意来源帧率补到 60 或 120 fps。NTSC 片源保持 1000/1001 帧率，例如 23.976 补到 59.94 fps。能对上时间点的画面直接使用原片帧；镜头硬切处不合成跨镜画面。慢动作由所选引擎补出中间帧，保持原片帧率并拉长时长，2x 和 4x 两种引擎都支持，8x 只支持系统引擎，成品不含原声。

内置 Core ML 模型在单独超分、超分加系统补帧时优先通过管道逐帧传输。外部 ncnn 模型、RIFE、动画去重和部分带透明通道的组合需要图片序列，日志会说明选路。两条路线都按临时空间分段，保留分段校验、硬件失败回退和必要的相邻帧上下文。直连省去中间帧目录，仍需为编码片段和最终封装预留空间。

视频估时最多预读前 500 个素材，优先使用本机校准。只有估算覆盖完整队列且处理参数匹配，才会用整批估时初始化倒计时。同一位置替换素材后可重新加载，系统会复核文件身份和修改时间。

视频设置可以开启素材清理。降噪有轻、中、强三档，另有去压缩方块和去色带，默认全部关闭。清理发生在去隔行和恒定帧率转换之后、AI 之前，过滤使用 10 位精度再转回 8 位画面。动画补帧还可以选择先合并连续的短重复画面，再在关键画面之间补帧，这个选项只支持系统补帧引擎。视频静帧预览不必体现清理效果，“试做”会使用当前清理设置。

视频 AI 超分会按实际完成帧数显示“已处理/总帧”；FFmpeg 的画面提取、目标倍率缩放、编码和成品合并/封装也会分别显示真实帧数或时长进度。普通进度约每 1 个百分点合并一次，超分进度还会计入当前帧百分比，每次保存完成都会更新计数。超分、独立缩放和补帧各阶段核对 PNG 数量，不逐段探测编码后的帧数。输出视频默认使用 Apple VideoToolbox HEVC 硬件编码，并优先直接预检真实目标分辨率；只有目标失败时才追加 720p 诊断，用来区分目标尺寸限制与硬件整体不可用。同一次批量任务中，后续同分辨率、同编码格式和同质量档的视频会复用已验证结果。Mac 界面在全部硬件候选未通过预检时会询问是否仅为本次任务改用 CPU 编码，命令行工具则保持自动回退。

批量任务会逐文件隔离故障。某张图片或某段视频读取、推理或质量验收失败，后续素材仍可继续。全局设置或工具预检失败、取消、拒绝 CPU 编码回退或恢复检查点写入失败会中止整批。

忠实图片按倍率输出且 AI 强度大于 0 时，会把相邻且输出目录相同的素材分组，同组图片通常共用一次模型加载。推理、目标倍率缩放与完整解码按最多 32 张、96 MP 分组，超大单图独占运行。忠实超分在创建工作目录前检查输出盘空间，单张、单独成组、适配显示器和照片保真处理也会检查。生成的中间图和成品按每像素 4 字节估算，照片保真还计入原图副本和所需的融合中间图，每组另留 256 MiB 余量。空间不足时该张或该组提示“临时空间不足”，其余组继续处理。

内存至少 32 GiB 且活跃 CPU 数至少为 8 的机器可在不同输出目录间最多两路并行，其他机器一次只运行一路。并发组共享 96 MP 推理像素预算，同一输出目录只允许一路写入。格式转换与 EXIF 转正仍按文件独立执行。结构质量审计每组最多 4 路，两组并行时合计最多 8 路。组内按输入顺序提交，跨目录并行时成品写入和完成事件可能交错，最终报告仍按输入顺序排列。合并缩放或解码失败时逐文件重试。合并推理进程异常退出时改为逐张推理，若无法重建推理目录，只将待逐张推理的图片记为失败。逐张推理仍使引擎异常退出的图片，本次运行中重试时会单独推理。

普通批次正常结束后移除成功项，全部成功则清空队列。队列全是可重试的失败项且未锁定续跑时，主按钮显示“仅重试失败 N 项”。如果又添加了素材，可点“仅重试失败项”，只处理仍在队列中的失败项。未参与和再次失败的素材按原顺序保留，已移除的失败项不会加回。重试结束后回到重试前浏览的素材，若已移出队列则显示剩余首项，同一次启动内暂停再继续也适用。只有参与重试的输入计入本次恢复记录。取消请求会传播到全部子处理器，先请求工具正常退出，若宽限期后仍未结束则强制终止该任务的进程。已通过验收并提交的输出保留。

图片与视频先写入输出目录内的隐藏暂存区，通过验收后同步暂存文件，提交前再次检查取消。支持排他重命名的卷由内核一次完成占名与改名。同名已占用时自动尝试 `-2`、`-3` 等编号。exFAT、FAT32 等不支持该操作的卷先排他创建空文件占名，再用成品替换它。两步之间异常退出可能在正式文件名下留下空文件，后续提交会避开它。若其他程序在这段时间替换了占位文件，新放入的文件可能被覆盖。成品改名和写入恢复记录也是两步，其间强制退出，恢复时可能重新处理并产生编号副本。

图片和视频批次处理期间，Dock 显示本批剩余文件数（已成功和已失败项都会扣除，视频帧进度不影响数字）。批次在后台结束时显示 ✓（全部成功）或 !（失败、取消或全局错误），跳动一次并发送系统通知；回到应用后清除结果角标。首次开始批次时才请求通知授权，可在“设置 → 完成提醒”关闭“处理在后台完成时发送通知”，关闭后仍保留 Dock 提醒。通知只含状态和数量，不含文件名或路径；“退出并稍后恢复”仅清除角标。命令行运行及界面测试不请求授权、不发送通知。

处理期间可以继续加入素材，移除或移动尚未开始的素材；每次改动先写入恢复记录再生效，写不进去就保持原样并提示。处理中加入的文件夹不重建子文件夹。“暂停”（⌥⌘P）会挂起正在运行的工具，继续后从原处接着做；应用在暂停时意外退出，挂起的工具会自动结束。“完成后动作”可以让 Mac 睡眠或退出应用，只对当前这一批有效，执行前有 60 秒可以取消；有文件失败时不会退出应用。

处理期间应用会阻止 Mac 因空闲而自动睡眠（屏幕仍可正常熄灭）。界面以约 30 FPS 合并高频阶段进度并批量发布工具日志，完成、失败和恢复事件仍立即处理。新任务只有在原子恢复基线成功落盘后才会真正启动。增量检查点写入失败会停止后续处理，尝试将已知进度保存为完整快照。用户主动取消、发生全局错误或拒绝 CPU 编码回退时，若还有未完成素材，应用会先同步保存续跑点，再显示“继续处理剩余 N 项”。原模式、设置和队列会锁定，放弃剩余任务需要确认。保存失败时要先重试保存才能继续。选择“退出并稍后恢复”时，应用先排空待发布的进度事件并保存恢复点，等待处理任务及其外部工具结束，再确认剩余队列。保存失败会取消这次退出。退出等待不包括视频估时另行启动的 FFprobe。

应用崩溃或系统重启后，下次启动若读到待恢复任务，会显示恢复卡片。点击“恢复”只准备内存队列，保留卡片和磁盘记录。已登记完成的文件不会重做，确认缺失的素材或输出会从本次恢复列表中排除并提示。真正开始时会重验待处理输入和已完成输出是否为可读普通文件，清理旧暂存目录，并同步写入同一任务标识的接管快照后才关闭卡片。若接管前素材或输出被移走或暂时不可读，可在卡片上点击“重新读取恢复记录”。只有任务标识、模式和设置一致才刷新队列和结果，不改写恢复记录、已有输出或设置。旧会话未恢复或忽略前不能启动新任务覆盖它。恢复状态由进程级所有权锁保护，应用包也禁止多开。正常结束与忽略会先清理记录中的暂存目录，再用 `preparing → committed` 同卷事务清理基线和日志。清理中断后，准备阶段回滚，已提交阶段继续清理。若外置磁盘永久缺失，可在忽略任务时二次确认放弃记录。

读取增量日志时会忽略缺少换行且语法不完整的最后一行，继续写入前将其截断。完整有效的尾行即使没有换行也会回放。有换行的损坏行或语法完整却无法解码的尾行会报错。启动时若确认基线或日志无法解码，应用会尝试归档并提示重新加入未完成的素材。暂时读取失败不会触发归档。能解码但缺少输入或输出的完成记录、缺少目录的工作目录记录会被跳过。保存完整快照时会尽量合并同一任务的日志。若日志暂时不可读，仍可能按内存状态写入快照并删除旧日志，仅记在日志里的进度可能丢失。

处理设置会自动保存。应用使用 macOS 本地 Vision 分析当前浏览素材，判断真实照片或漫画插画并显示置信度与标签证据；GUI 分析最多一路，快速切换时取消旧请求，已开始的底层分析安全收尾后再处理下一项。推荐与预览核对同一源文件版本，刷新损坏或缺失的素材会清除旧建议；未改变文件的刷新会保留关闭建议及撤销采用的状态。建议不会上传素材，也不会未经确认修改模型。“比较忠实超分模型”启动时重新分析当前输入，对 320×320 人脸或主体局部分别执行两条候选模型；“忠实 / 生成式局部对比”对同一个 128×128 局部分别运行 Real-ESRGAN 与 VOSR，以统一 4x 尺寸并排展示。对比生成期间若源文件被替换，会拒绝旧结果并清理临时目录，允许重试。两个对比窗口都只在用户点击后修改选项，不会自动开始整图处理；CLI 抽样策略和处理参数格式不变。

模型按素材选择：真实照片可选“照片增强（锐利）”、“照片保真（自然）”或“照片快速（轻量）”；漫画、AI 插画优先选“动漫插画（细节）”；连续动画视频优先选“动漫视频（快速）”。照片增强会强化感知纹理，照片保真使用官方 Real-ESRNet MSE 权重减少 GAN 纹理臆造并优先保持结构。内置照片快速在 2× 使用 SPAN，ncnn 回退使用 x2plus，在 3× / 4× 使用轻量的 realesr-general-wdn-x4v3（3× 先推理 4× 再以 Lanczos 缩小），细节少于照片增强，适合干净原图、批量预览和 8 GB Mac；默认模型与自动推荐保持不变。视频可以选择自动、HEVC、H.264、HEVC 10 位、ProRes 422 或 ProRes 422 HQ 编码，并提供节省空间、均衡和高质量三档。HEVC 10 位与 ProRes 仍由 8 位 AI 画面编码，10 位减少的是压缩渐变断层。ProRes 自动使用 MOV，质量档对 ProRes 不起作用；MP4 会在开始前拒绝。MP4 保留封面图为 attached_pic，MKV 保留封面附件，MOV 会在开始前说明无法携带封面；MP4 和 MOV 写入时间码轨，MKV 写入时间码标签。显存分块选“自动”时，Real-ESRGAN 仅遇到内存分配错误才按 0 → 128 → 64 → 32 重试，8 GiB 及以下机器从 128 开始；手动分块不自动调整。单张、批量组及视频分段都先清理失败推理的暂存输出再重跑，最终成品仍通过完整验收后提交。高级设置支持 Real-ESRGAN TTA 自集成增强；它会显著变慢，适合少量重要素材。

照片有假字或塑料感时，在忠实超分检查器选择“低 AI 感预设”：自然模型、25% AI 与原图插值融合，并自动保护文字。降低 AI 强度会减少新增细节，0% 跳过神经网络，仅做原图插值。Apple Vision 只提供文字位置，不重画识别出的字符串；保护区仍可能模糊，不能恢复原图已缺失的笔画。模糊小字可能漏检，可点击“框选保护区域…”补充整块告示牌、标志或其他敏感细节；支持鼠标拖动和百分比键盘微调。手动框按当前素材文件与 SHA-256 保存，源文件改变后必须重新框选，不能跨文件套用。旧设置与旧续跑任务保持原有行为；这些选项不作用于视频或生成式重绘。局部模型/引擎对比展示未经此处融合的原始模型效果。启用后的输出名为 `-Natural-倍率x.<所选格式扩展名>`，同名时自动编号。

图片的“处理方式”必须按目标选择：默认“忠实超分”尽量保持人物、文字和结构，支持 2x–4x；“生成式重绘（实验）”固定 4x，会利用随机种子创造新的可信纹理，感知观感可能更强，但并不代表恢复了真实细节。它可能改写五官、文字、标志、证件和微小物体，且当前生成式输出不保留透明度，透明或半透明区域会变为不透明；需要透明背景时请选择忠实超分。生成式输出名独立使用 `-GenAI-4x.<所选格式扩展名>`，界面在处理方式、开始操作和双引擎对比旁用文字与警示图标说明限制。相同输入和种子可复现，较大图片使用共享全局噪声的重叠分块以减少接缝。

忠实图片的“输出尺寸”可选“按倍率”（默认，保持原有 2×–4× 行为）或“适配显示器”。目标菜单先列已连接显示器当前显示模式的实际像素（不是逻辑点数），再列不重复的 4K（3840×2160）、5K（5120×2880）、6K（6016×3384）预设；已保存但断开的显示器继续按保存的像素尺寸处理。默认“填满（居中裁切）”会在画布上标出保留区域，方向与色彩规范化后先裁切再推理；“完整保留”不裁切，结果按比例落在目标范围内。系统自动选择最小够用的 2× / 4× 档（原生 4× 模型仍推理 4×），然后以 Lanczos 精确缩放；原图已覆盖目标时跳过 AI，超过 4× 时提示继续插值放大。文件名使用目标尺寸，例如 `photo-AI-3840x2160.heic` 或 `photo-AI-fit3840x2160.png`。

“长边像素 / 短边像素 / 宽度像素 / 高度像素”按指定像素输出并保持原比例，同样自动选择 2× / 4× 档再用 Lanczos 精确缩放，原图已够大时跳过 AI。可填 1–32768，最长边不超过 32768 像素、总像素不超过 4 亿，超出的图片单独失败。它与适配显示器一样，不能与照片保真处理同时使用。

适配显示器 v1 只支持忠实超分，不能与照片保真处理（降低 AI 强度、自动文字保护或本次处理图片的手动保护框）同时使用；照片保真模型本身可正常选择。任务逐张处理并保持输入提交顺序，每张需要 AI 的图片重新加载模型，暂不复用合并推理。设置中会禁用不兼容选项。移出队列的图片仍保留保护框，重新加入原图后继续生效。

### 视频区间与中断恢复

在“处理范围”中按当前画面设置起点和终点，用“添加区间”（⌥⌘N）继续标记。每个来源最多可选 32 段，按时间排列，允许相邻，不可重叠。每段独立命名、封装和校验。队列仍按来源计数。CLI 单区间可用 `--start` 和 `--end`，多区间重复传入 `--range`，两种写法不可混用。

在工作台可查看已完成的分段和当前区间。中断后从恢复卡片选择“接管并继续”。程序重新核对素材、配方、分段签名和连续有效的成品，从第一个缺失或损坏的分段重做。已发布区间无需重复出图。选择“清理未完成缓存”会丢弃未完成任务的暂存分段，保留原片、队列和已发布成品。CLI 命令需显式加 `--resume`，并以相同参数和输出目录重启。

### 查看结果与设为壁纸

图片批次结束后，工作台的“队列 / 结果（N）”可以切换到本次启动期间的成功结果；原图与结果按输入顺序配对，失败项仍留在队列等待重试。清空队列不会清除结果，可单独“清除结果列表”（只移除列表，不删除文件）。结果只保存在内存中；重启后不保留，从崩溃恢复的旧输出没有原图配对，也不会加入结果列表。取消或全局错误导致批次未返回报告时，已提交输出仍由原有处理详情和续跑记录保留，不追加到对比列表。

选中结果后可切换点击对比、左右并排、滑块或四宫格。四宫格按结果顺序排列，可限定为同一原图已有的不同模型成品。选“适应窗口”或 100%、200%、400% 查看实际像素。拖动画布可同步平移。点击画布聚焦，按住空格临时查看原图，松开还原。方向键切换结果，⇧ 加方向键平移。

对比工具条的“全屏”（⇧⌘F）会收起队列、检查器和处理详情，把批次进度与开始/取消操作移到自动隐藏的窗口工具栏；指针移到屏幕顶部可显示工具栏。Esc、⇧⌘F 或系统退出全屏后恢复布局。原本已处于系统全屏的窗口只切换对比布局，退出对比仍保留系统全屏。1:1 模式会按新的画布尺寸和屏幕缩放比例重新计算，缩放、平移及键盘操作与普通窗口一致。

对比使用独立的 ImageIO 分级加载管线，支持 PNG / HEIC / JPEG / AVIF 等系统可解码格式，最多两路解码、256 MiB 缓存，只绘制可见区域；原工作台的 2048 像素与 96 MiB 缓存约定不变。超出缓存预算的单图只由正在显示它的视图持有，内存压力会清除对比缓存。最大加载档位为 32768 像素，超过该边长的图片无法逐原生像素查看；8K 流畅度仍需在真实 GPU 上验收。

画布顶部和结果行右键菜单都有“设为壁纸”：主操作默认使用处理时选择且仍连接的显示器，否则使用当前窗口所在屏幕；展开菜单可指定当前、某台或全部显示器，沿用每屏现有的缩放、裁切和填充色设置。操作只影响各屏当前桌面空间（Space）。多屏设置按屏执行，若中途失败会提示，已成功的屏幕不会回滚。结果被删除或移动时提示“结果文件已不存在”，可从列表移除；不做书签找回。

静态图默认输出 PNG，可选 JPEG、HEIC、WebP、16 位 TIFF，以及系统支持的 AVIF 和 JPEG XL。JPEG 遇到透明像素会改存 PNG。有损格式保留原标准、高和最高三档，也能指定 60–100 的整数质量。100 仍为有损档。WebP 和 JPEG XL 另有无损选项，TIFF 可选 LZW、ZIP 或无压缩。预估体积只供参考，纹理和噪点会影响最终大小。JPEG XL 需要系统能解码，当前不写入拍摄信息。

保持拍摄信息时，支持的格式可写入相机、镜头和曝光等数据。默认不写位置，按需开启“包含位置”。可选跟随原图色域或转成 sRGB。16 位 TIFF 可保留原图插值和融合产生的高精度分量，无法补回模型输出已经量化的细节。

GIF、APNG 和动态 WebP 按动图处理：先由 ImageIO 还原每一帧的完整画面，再以每组最多 32 帧走与静态图相同的忠实超分、透明度和质量闸门，像素相同的帧只推理一次。成品默认沿用原格式，也可在“动图格式”或用 `--animated-format` 改为另外两种；选择 HEIC、JPEG 等静态格式不影响动图。同格式输出保留文件里的原始延迟数值和循环次数；换格式时按播放器实际显示的时长换算。保存前会读回成品，核对帧数、每帧延迟、循环次数和尺寸，并抽查首、中、末三帧画面。GIF 每帧使用独立的 256 色调色板，半透明像素会变成全透明或不透明。动态 WebP 会把连续相同的帧合并成一帧，总时长不变。任何一帧失败，整个动图都不输出。动图不支持生成式重绘、适配显示器、自定义尺寸和文字保护。动态 AVIF、HEIC 和 JPEG XL 只处理第一帧。

忠实超分默认在兼容的源 RGB 色彩空间中工作并嵌入同一 ICC，也可在设置或命令行用 `--color-space srgb` 转为 sRGB；未带配置文件、灰度、CMYK、Lab、索引和 HDR 来源沿用兼容路径。生成式引擎使用自己的工作色彩空间并保留来源的兼容广色域。

应用会在保存前执行分级图片质量闸门：除尺寸和完整解码外，还以 192 像素结构指纹检查空白、异常透明、整体明暗崩坏、主体结构错位和重复网格/周期性拼块。忠实路线使用严格阈值；生成式路线允许合理创意变化，只拦截主体完全失配。手机照片的 EXIF 方向会在推理前转正并清除旧方向标记，避免竖拍图旋转。成功审计的结构、边缘、颜色误差和周期性指标会写入处理日志；失败输出会自动删除，不会作为完成文件交付。

视频合成会逐条判断音轨：AAC、ALAC、AC-3/E-AC-3 和 MP3 直接无损重封装，其他音轨才按质量档转为 AAC，避免兼容音轨被二次有损压缩。有音轨且视频轨相对容器起点的延迟超过 0.0005 秒时，封装会补回视频偏移。开启“保留媒体元数据与章节”时才显式映射来源元数据和章节。逐帧管线内部使用 8-bit SDR Rec.709 和恒定帧率，其他素材在提取画面时自动转换：旋转标记直接转正，隔行视频去隔行，可变帧率按时间戳重建为恒定帧率，HDR（PQ、HLG）、10-bit 和广色域转换为 SDR Rec.709，非方形像素保持原显示比例。“HDR 视频”设为“保留 HDR（系统补帧）”（命令行 `--hdr keep`）时，HDR 和广色域视频可以用系统引擎补帧而不转换：画面以 16 位在内存中从解码送到补帧和编码，不写临时图片，成品为 HEVC 10 位（默认）或 ProRes，并保留色域、亮度曲线和范围标记。HEVC 成品还保留 HDR10 的母带与最高亮度信息，这时由 CPU 编码；杜比视界的动态元数据不保留。AI 放大、RIFE 和“动画先去掉重复画面”不能与它同时使用，会在开始前说明。普通视频选择此项后颜色处理不变，只是同样不写临时图片。转换不写中间视频，也不二次压缩；设置里会提前列出当前素材的转换。只含 Dolby Vision 专用画面的视频会在推理前明确拒绝。

字幕默认保留。“输出容器”为自动时，SRT、WebVTT 和 MP4 自带字幕写入 MP4（统一为 `mov_text`），带 ASS、PGS、DVD、DVB 字幕或字体附件的素材改用 MKV 原样保留。MP4 只能记录三字母语言代码。指定 MP4 时，放不进去的字幕会略过并在处理前说明。慢动作成品不保留字幕。开始处理前会先试写一次字幕轨，容器不支持时立即报错。访达快速查看和 QuickTime 不能直接播放 MKV。

视频时间从首个画面算起，含起点、不含终点。截取的音频重新编码为 AAC，文本字幕、字体和章节随区间处理。图形字幕无法精确裁剪，开始前会说明。试做可选 3、5、10 秒，从当前画面附近取样，片尾会往前移，短片取全片。完成后打开原片和成品的同步播放器。试做不影响队列、区间记录或正式续做进度。

保存前用 FFprobe 独立核对成品分辨率、帧率、视频时长、音轨数量与编码。帧率容差为 `max(0.01, 目标帧率 × 0.1%)`，视频时长容差为 `max(0.5, 2 / max(1, 目标帧率))` 秒。成品明确报告帧数时才比对，允许相差 1 帧。各音轨相对画面的起点偏移最多可变化 0.25 秒。输入和输出音轨时长都为正时，取输入音轨时长和成品中该轨可用时长的较小值验收。可用时长从该音轨起点（最早按容器起点算）到视频结束，最短为零。若输入音轨时长由容器或视频时长估算，也接受输入估算时长与成品视频时长的较小值。每种期望时长的容差取 0.35 秒与该时长的 1% 中较大者。

FFmpeg 还会检查开头最多 16 帧是否交替出现黑帧，并抽查画面冻结，每个窗口最长 3 秒。按原片和成品较短时长，3 秒以内取一窗，超过 3 秒至 12 秒通常取首尾两窗，更长取首尾及中间三个等距窗口，起点相距不超过 0.01 秒的窗口只取一个。通常一次扫描成品，多窗冻结事件缺少窗口标识时（如 FFmpeg 7）改为逐窗复查。只有成品窗内最长冻结达到 1.25 秒才检查原片同窗，两者的最长冻结时长之差超过 0.75 秒且成品更长时才拦截。

诊断报告会列出芯片与内存、内置 Core ML 模型文件完整度和最近的有效校准。主目录简写为 `~`，完整报告仍可能包含文件名和其他路径。

“导出诊断”默认生成结构化脱敏报告：保留版本、非路径设置、工具状态/来源类别、匿名素材数量与安全错误分类，但不读取素材文件属性，也不保存文件名、绝对路径、工具命令、媒体标签或逐行日志；匿名明细最多展开 100 项，避免超大队列阻塞界面。确需深入排查时可以显式选择“完整报告”，应用会再次说明风险并要求确认；两类报告都通过带 0600 权限且无扩展 ACL 的临时文件原子替换。日志区默认复制脱敏摘要，复制完整日志也需要单独确认。长任务的底层工具输出会实时转发，内存中只保留最后 1 MiB 作为失败诊断，避免逐帧日志无限累积。

## 命令行

下面的示例从项目根目录运行。也可以将 `.build/release` 加入 PATH，再直接使用 `jgv-cli`。

```bash
.build/release/jgv-cli version
.build/release/jgv-cli probe 相机.dng
.build/release/jgv-cli image 相机.dng --model photo-fast --scale 2 --crop 3:2 --crop-focus 0.7,0.5 --pre-denoise light --protect-faces --format tiff --tiff-compression zip
.build/release/jgv-cli image 照片.jpg --grain 12 --grain-seed 42 --sharpen light --format webp --quality 92
.build/release/jgv-cli video-upscale 短片.mp4 --rotate 90 --crop 12:0:12:0 --scale 2
.build/release/jgv-cli check
.build/release/jgv-cli install-generative-models /path/to/JiGuang-VOSR-CoreML.zip
.build/release/jgv-cli recommend input.jpg more-inputs.jpg
.build/release/jgv-cli presets
.build/release/jgv-cli image input.jpg --preset "照片 2× 自然" --output ~/Pictures
.build/release/jgv-cli compare input.jpg --output preview-directory
.build/release/jgv-cli compare-engines input.jpg --model realesrnet-x4plus --seed 42 --output preview-directory
.build/release/jgv-cli audit-image input.jpg output.png --scale 4 --engine faithful
.build/release/jgv-cli audit-video source.mp4 output.mp4 --scale 2 --expected-fps 60
.build/release/jgv-cli batch-image a.jpg b.jpg c.jpg -- --scale 2 --model realesrnet-x4plus --output output-directory
.build/release/jgv-cli image input.jpg --scale 2
.build/release/jgv-cli image input.jpg --scale 2 --model photo-fast
.build/release/jgv-cli image input.jpg --scale 2 --format heic --quality high
.build/release/jgv-cli image input.jpg --fit-display 4k --format heic
.build/release/jgv-cli image input.jpg --fit-display 1920x1080 --display-fit fit
.build/release/jgv-cli batch-image a.jpg b.png -- --fit-display 5k --display-fit fill
.build/release/jgv-cli batch-image a.jpg b.png -- --scale 2 --format jpeg --quality maximum
.build/release/jgv-cli image input.jpg --scale 2 --model realesrnet-x4plus --ai-strength 0.25 --protect-text
.build/release/jgv-cli image input.jpg --engine generative --seed 42 --color-alignment adaptive
.build/release/jgv-cli interpolate input.mp4 --fps-factor 2
.build/release/jgv-cli interpolate input.mp4 --interpolation-engine system --target-fps 60
.build/release/jgv-cli interpolate input.mp4 --interpolation-engine system --slow-motion 4
.build/release/jgv-cli image input.jpg --long-edge 3000 --name-template '{name}-{width}x{height}'
.build/release/jgv-cli batch-image photos -- --scale 2 --output output-directory --preserve-folders --preserve-dates
.build/release/jgv-cli enhance input.mp4 --scale 2 --fps-factor 2
.build/release/jgv-cli enhance input.mp4 --scale 2 --fps-factor 2 --codec hevc --video-quality high --tta
```

`image` 和 `batch-image` 的 `--fit-display` 与 `--scale` 互斥；`--display-fit fill|fit` 默认为 `fill`，需要同时指定 `--fit-display`。`--strip-metadata` 用于图片时不写入拍摄信息，用于视频时不保留来源元数据和章节；图片默认不含拍摄地点，加 `--keep-location` 才保留。视频命令用 `--container auto|mp4|mov|mkv` 选择输出容器，`--no-subtitles` 不保留字幕与字体附件；用 `--start`、`--end` 只处理其中一段，时间写秒数或 `[时:]分:秒`，可以只写一个，例如 `jgv-cli video-upscale clip.mkv --start 1:02.5 --end 1:10`。

`--long-edge`、`--short-edge`、`--width`、`--height`、`--fit-display` 和 `--scale` 只能选一个。

素材清理命令行选项为 `--denoise off|light|medium|strong`、`--deblock` 和 `--deband`。系统补帧的动画去重复帧选项为 `--dedupe`，RIFE 会在开始前拒绝该选项。

视频补帧的 `--fps-factor` 只接受 2 或 4，`--target-fps` 只接受 60 或 120，`--slow-motion` 只接受 2、4 或 8；`--target-fps` 不能与另外两个同时使用。分段空间默认 6 GB，CLI 的 `--chunk-gb` 和 Core 接受 1–64 GB（可含小数），界面滑块为 2–16 GB，步长 1 GB。无效参数会报错，不会改用默认值。`audit-video` 的 `--expected-fps` 须为 0.000001–1000000 之间的有限值，`--expected-frames` 如指定须为 1–2147483647 的整数。省略帧数时按原片时长和预期帧率估算，超出可处理范围会报错。

### 脚本自动化

默认输出中文进度。加 `--json` 后，标准输出为 UTF-8 行分隔 JSON（NDJSON），每行一个独立对象，适合边运行边读取。参数可放在命令前，批量任务也可放在分隔符 `--` 之后。文件名恰好为 `--json` 时请写成 `./--json`。重定向到文件时，确认不会覆盖已有记录。

```bash
jgv-cli --json batch-image ./原片 -- --preset "照片 2× 极速" --output ./成品 > ./本批记录.ndjson
jgv-cli compare ./原片.mp4 --at 1.25 --left-model photo-fast --right-model photo-fast --right-denoise light --output ./审片
jgv-cli video-upscale ./原片.mp4 --range 1-3 --range 00:04-00:06 --scale 2 --resume --output ./成品 --json
jgv-cli benchmark
jgv-cli --json benchmark --show
```

每行包含 `schema`、`command`、递增的 `sequence` 和 `event`。处理命令先给出 `start`，随后可见 `progress`、`log` 与 `working_directory`。`result` 记录已提交成品或单项失败，视频区间另带 `videoRange`。检查、探测和基准等命令将结构化数据放在 `result.data` 下。最后一行 `summary` 包含退出码，处理任务还列出总数、已尝试、成功和失败数量。中途中断时，已尝试数可以少于总数。脚本应同时检查退出码及已经发布的成品。

| 退出码 | 含义 |
| --- | --- |
| 0 | 成功 |
| 1 | 参数、环境或处理失败 |
| 2 | 批量任务部分失败，已有成品仍保留 |
| 130 | 已取消 |

`benchmark` 和 `benchmark --show` 省略 `--json` 时输出一份完整的 JSON 报告。需要统一的事件流时再加 `--json`。命令行记录可能包含素材路径和日志，请像处理原片一样妥善保管。

## 开发与测试

```bash
./scripts/validate-project.sh
swift build --disable-sandbox -c debug -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
swift build --disable-sandbox -c release -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
.build/debug/jgv-selftest
.build/release/jgv-selftest
(
  for script in scripts/*.sh; do
    bash -n "$script" || { echo "Shell 语法错误 $script" >&2; exit 1; }
  done
)
bash scripts/publish-update-test.sh
swiftc -typecheck scripts/update-signing.swift
./scripts/release-version.sh
./scripts/test-fast-photo-download.sh
./scripts/build-app.sh
./scripts/verify-release-artifacts.sh --signature ad-hoc "dist/JiGuang Vision.app" dist/JiGuang-Vision.zip
./scripts/regression-test.sh
./scripts/regression-generative.sh
./scripts/ci-media-smoke.sh "dist/JiGuang Vision.app"
./scripts/ui-smoke-test.sh
./scripts/system-stress-test.sh quick
./scripts/package-generative-models.sh
```

`validate-project.sh` 不依赖 AI 模型。它先逐个检查 `scripts/` 下的 Shell 脚本语法并指出出错文件，核对自动版本与 CHANGELOG 标题、Info.plist 无版本和旧更新键、正式 feed 和 32 字节 Base64 公钥。更新签名脚本只做 typecheck，`publish-update-test.sh` 用临时仓库和离线模拟命令验证更新源配对、标签、已跟踪文件与旧清单备份。另核对模型清单，编译检查 GUI 驱动，运行无界面的预览合成、素材缓存与推荐回归，检查 Swift 包解析与行尾空白。公钥仍为占位符时，脚本会在更新配置检查处明确失败，阻止继续发行。CI 配置保留 macOS 14/15/26 的 Debug/Release 严格构建、自检、打包与签名验证，当前 CI 停用；自托管更新由本机发布脚本执行。真实 GPU、VOSR Core ML 与 Accessibility GUI 回归仍需对应环境。

当前机器如果只安装 Apple Command Line Tools，通常不包含 XCTest/Testing 模块，因此项目提供了不依赖 Xcode 测试框架的 `jgv-selftest`。自检在内存中验证设置和实测速度，模型安装和子进程标记使用独立临时目录。

`JGV_ISOLATED_TOOL_DISCOVERY=1` 或非空的 `JGV_UI_SMOKE_TEST_ROOT` 会让工具查找跳过用户 Application Support、自动探测的 `dist/` 和当前目录本身，仍可使用包内资源、`JGV_RESOURCES_DIR`、可执行文件所在目录、`vendor/` 和显式指定的模型路径。自检和 `regression-test.sh`、`ci-media-smoke.sh`、`build-app.sh`、`verify-release-artifacts.sh` 启动的 `jgv-cli` 都隔离工具查找，清除继承的 `JGV_GENERATIVE_MODELS_DIR`。`regression-test.sh` 默认用 `JGV_RESOURCES_DIR` 指向 `dist/JiGuang Vision.app/Contents/Resources`，需先准备好应用包。

`verify-app-runtime.sh` 在隔离环境中以 `--jgv-release-launch-probe` 启动主程序。程序在进入 SwiftUI、取得实例锁前创建 `MediaProcessor`，打印 `JGV_RELEASE_LAUNCH_PROBE_OK` 并退出。脚本要求在时限内正常退出、收到该标记且未检测到动态链接错误，这项检查不验证窗口和交互。

`ui-smoke-test.sh` 在隔离的应用副本上验证 Core ML 照片极速、估时与缓存、ncnn 阻塞后的取消和续跑、局部失败重试及更新窗口。更新测试只用本机回环服务，错误签名必须被拒绝。诊断复制使用专用测试剪贴板。测试会切换前台窗口，需要当前终端的辅助功能权限。

长队列回归可运行 `xcrun swift scripts/workspace-longevity-test.swift <应用.app> <尚不存在的测试目录>`，生成 500 项图片夹具并按固定序列进行 150 次跨行选择；加 `--keyboard` 改用真实方向键。加 `--profile` 则使用已选定官方 Xcode 的 Instruments Time Profiler 录制 45 秒。测试须与其他原生 UI 自动化、构建和性能测试分开执行，避免焦点与负载相互影响；原始 `.trace` 含本机环境信息，不应直接公开分享。取样方法、复测波动及内存边界见 [基准记录](BENCHMARKS.md)。

性能实测与硬件基准记录见 [BENCHMARKS.md](BENCHMARKS.md)，候选模型的实测取舍见 [MODEL_EVALUATION.md](MODEL_EVALUATION.md)，当前能力与支持边界见 [PRODUCT_STATUS.md](PRODUCT_STATUS.md)。

构建结果位于 `dist/JiGuang Vision.app`，适合分发的应用压缩包为 `dist/JiGuang-Vision.zip`；生成式模型包为 `dist/JiGuang-VOSR-CoreML.zip`，每次发布新的 GitHub Latest Release 时都附上这份跨版本通用的模型包。普通本地构建使用明确的 ad-hoc 签名；Developer ID 签名与公证需另行配置 Apple 凭据，使用 `scripts/sign-and-notarize.sh` 完成签名、公证、Stapling 与 Gatekeeper 验证。自托管更新发布步骤见上文。测试与打包脚本默认把 Swift 模块缓存放在 `/tmp` 的本地临时目录，避免 iCloud 文件提供器驱逐 `.build` 内容后让编译随机停滞；可用 `JGV_SWIFT_SCRATCH_PATH` 指定持久的本地缓存。项目若放在 iCloud 同步的“文稿”目录，文件提供器可能稍后给松散 `.app` 重新附加 FinderInfo；ZIP 已在临时目录解压并通过严格签名验证，分发时应以 ZIP 为准，`setup-macos.sh --install` 也会在复制到 `/Applications` 后清理扩展属性并重新签名。第三方版权信息见 [THIRD_PARTY_NOTICES.md](Resources/THIRD_PARTY_NOTICES.md)。
