# JiGuang Vision

**JiGuang Vision** 是由 **JiGuang** 开发的原生 macOS 本地 AI 影像增强工作室，提供四类核心任务：

- 图片超分
- 视频超分
- RIFE 视频补帧
- 先超分、再补帧

应用使用原生 SwiftUI 界面，推理由 Real-ESRGAN ncnn Vulkan 和 RIFE ncnn Vulkan 完成本地执行，Apple Silicon 通过 Vulkan / MoltenVK 使用 Apple GPU；视频解码、硬件编码和音轨处理由 FFmpeg 完成。图片任务还提供独立的实验性 VOSR 0.5B 生成式重绘引擎，使用原生 Core ML/Metal 离线执行，不依赖 Python。应用从自托管更新源下载更新，通过 Ed25519 与 macOS 代码签名双重验证。

产品代码、界面与处理工作流独立维护；Real-ESRGAN、RIFE、VOSR、FFmpeg 等第三方组件按各自许可证使用，详见版权声明。

## 一键准备并安装

要求：macOS 13 或更高版本、Apple Silicon Mac，已安装 Xcode 16 或更高版本的 Command Line Tools（项目使用 Swift 6 语言模式）。当前 Real-ESRGAN 后端为 arm64 原生构建，暂不宣称支持 Intel Mac。部署目标仍为 macOS 13，但 GitHub Actions 没有 macOS 13 Runner，自动化测试只覆盖 macOS 14、15 和 26；macOS 13 上的兼容性未经 CI 验证。

```bash
./scripts/setup-macos.sh --install
```

脚本会：

1. 检查 FFmpeg，缺少时通过 Homebrew 安装，并在发布包中打包 FFmpeg、FFprobe 及所需动态库；
2. 下载 Real-ESRGAN 模型，并用当前版 ncnn/MoltenVK 构建原生 arm64 后端（兼容 M5 与 macOS 26）；
3. 只下载 RIFE 4.6 所需的通用二进制和模型，跳过压缩包中约 400 MB 的旧模型；
4. 校验所有 AI 二进制和模型的 SHA-256；照片快速模型从本仓库 `model-assets-v1` Release 获取，私有仓库优先使用 `GH_TOKEN`，未设置时尝试本机已登录的 `gh` 读取资产；下载失败时可用 `uv` 和 `ncnnoptimize` 从官方权重转换，并复核固定产物哈希；
5. 构建自包含的应用和 ZIP 发布包、临时签名，并安装 `JiGuang Vision.app` 到 `/Applications`。最终用户运行应用不需要 Homebrew。

默认应用包不内置 681 MB 的生成式模型。同版本 GitHub Release 会同时提供应用 ZIP 与 `JiGuang-VOSR-CoreML.zip`；若要使用“生成式重绘（实验）”，可在应用的“本机环境”中直接打开 Release 下载页，下载后点击“安装 VOSR 模型包…”选择该 ZIP，不需要打开终端。应用会在解压前拒绝路径穿越、符号链接和异常体积，逐个核对 16 个 Core ML 图与权重的大小及 SHA-256，安装后再次复核，并在替换旧模型时保留带时间戳的安全备份。GUI 与 CLI 通过同一把目标锁串行化安装；旧模型使用内核原子交换替换，不会出现目标目录短暂缺失。复制与校验阶段可以安全取消；进入交换后会完整复核，并以持久化 marker 在崩溃后继续备份或原子回滚。若极端故障令回滚也失败，界面和 CLI 会明确显示警告及实际生效的模型状态。

命令行环境也可调用完全相同的安装器：

```bash
.build/release/jgv-cli install-generative-models /path/to/JiGuang-VOSR-CoreML.zip
```

模型最终安装到 `~/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml`。为兼容既有模型、设置和任务恢复记录，当前版本继续沿用这个内部数据目录；界面和应用包名称已统一为 JiGuang Vision。模型来源、转换说明和使用限制都随模型包提供；`scripts/install-generative-models.sh` 仍作为开发环境的兼容入口保留。

## 自动更新

打包后的应用在启动 5 秒后检查一次 `https://apps.jiguang.fun/updates/vision/update.json`，之后每 4 小时检查一次；也可从“JiGuang Vision → 检查更新…”手动检查。检查始终自动启用，设置中只保留完成提醒，不再需要 GitHub 访问令牌。自动检查失败保持静默，手动检查会说明错误、提示已是最新版本或询问是否重新启动。

只有 build 更大、且满足最低 macOS 版本的更新才会下载到 `~/Library/Caches/com.jiguang.visionmac/Updates`。下载遇到可重试的网络错误时，优先续传（无续传数据则重新下载），依次等待 5、15、45 秒，总共最多尝试 4 次。解压前校验 ZIP 长度与内置公钥的 Ed25519 签名，解压后校验唯一顶层应用、bundle ID、构建号和全部架构及嵌套代码的严格签名。当前应用有 Team ID 时，新包还必须属于同一团队；ad-hoc 签名没有 Team ID，仍须通过其他全部校验。解压与校验在后台执行，每次启动会清理上次暂存包和残留交换包。

校验完成后，工作区顶部显示“已下载”横幅，全屏对比时隐藏。关闭横幅只隐藏提示。正常退出时通过原子交换安装，也可点击“重新启动以更新”；处理中、预览生成、模型安装、扫描或恢复记录收尾期间不能立即重启。应用或所在目录不可直接写入、或应用属于 root 时，退出不会安装；点击重新启动会请求管理员密码，取消密码提示不会报错。

从只读卷或 Gatekeeper 的 AppTranslocation 目录运行时不更新，需先移到“应用程序”。裸 `swift run`、设置了 `JGV_UI_SMOKE_TEST_ROOT` 的界面测试，以及 `JGV_DISABLE_UPDATES=1` 的进程完全禁用检查、下载与安装。运行时验证脚本会显式设置后者。

测试入口是启动参数 `-UpdateFeedURL <url>`，仅从 UserDefaults 参数域读取；接受 HTTPS，或 `localhost` / `127.0.0.1` 的 HTTP 地址。测试源仍须使用真实更新密钥签名。相关代码和脚本：

- `Sources/JiGuangVisionCore/UpdateManifest.swift`、`UpdateInstaller.swift`：清单、验签、暂存校验与替换。
- `Sources/JiGuangVisionMac/UpdateController.swift`、`UpdateBanner.swift`：检查、下载、横幅和提示；`JiGuangVisionMacApp.swift` 接入菜单与退出安装。
- `Sources/jgv-selftest/UpdateSelfTests.swift`：更新自检。
- `scripts/update-signing.swift`、`publish-update.sh`、`release-version.sh`：密钥、发布和版本生成。

## 发布更新

```bash
# 先更新 CHANGELOG.md，再为发布提交创建标签。
git tag vX.Y.Z
./scripts/build-app.sh
./scripts/publish-update.sh [release-notes.txt]
```

版本号由 `scripts/release-version.sh` 选取 HEAD 可追溯的最高 `vX.Y.Z` 标签，build 是 `git rev-list --count HEAD`；可用 `APP_VERSION` / `APP_BUILD` 覆盖，脚本会验证三段式版本和正整数构建号。`build-app.sh` 将两者写入成品 Info.plist，源模板不保存版本值。

发布脚本先核对 `dist/JiGuang Vision.app` 与 `dist/JiGuang-Vision.zip` 内的版本和 build、严格代码签名、对应标签、钥匙串公钥及服务器已发布 build。随后签名 ZIP，先上传 `JiGuang-Vision-<version>-<build>.zip`，再原子替换 `update.json`，最后核对服务端 build 并逐字节比较下载回的 ZIP。只有 HTTP 404 视为尚未发布；其他服务器错误会中止。可通过 `UPDATE_SSH_TARGET`、`UPDATE_REMOTE_DIR`、`UPDATE_FEED_URL` 覆盖默认服务器 `root@64.81.112.34`、目录 `/var/www/updates/vision` 和正式 feed。正式发行仍应先按需要完成 Developer ID 签名与公证，并保留匹配的 app/ZIP；第三方源代码及可选模型包继续单独分发。

签名密钥已在发布用的 Mac 上创建，公钥写在 `UpdateConfiguration.publicKey`。换电脑时，从 1Password 恢复“JiGuang Vision update signing”这条登录钥匙串条目，再用 `swift scripts/update-signing.swift public-key` 核对公钥。不要重新运行 `create-key`，否则新密钥和已安装的副本不匹配。`public-key` 与 `sign <file>` 找不到密钥会报错，绝不自动生成。

**签名密钥必须备份到 1Password。** 私钥只保存在本机登录钥匙串，位置为“钥匙串访问 → 登录 → JiGuang Vision update signing”；脚本不打印私钥、不写私钥文件。密钥丢失后，已安装副本再也收不到可验证的更新，只能逐台手动重装。第一个带新更新机制的版本也需要在每台 Mac 上手动安装一次。

## 使用

1. 打开“应用程序”中的 JiGuang Vision。
2. 选择任务，拖入图片或视频，也可以扫描文件夹；多文件拖放会保持原始顺序并一次更新队列，文件夹会在可取消的后台任务中递归扫描，不会阻塞界面。Finder 中多选素材后使用“打开方式”同样会一次加入完整队列。
3. 选择模型、倍率、补帧倍数和输出目录。
4. 点击“应用设置后开始”。

工作台中央显示当前浏览素材；点击队列或使用方向键切换预览不会改变批处理顺序。图片和视频分别记住本次使用中的浏览位置，往返切换任务类型后会回到各自的素材。队列分隔条可拖动或用上下方向键调整；小窗口展开处理详情时会临时收缩队列，收起详情后恢复之前的高度。设置可用工具栏按钮或 ⌥⌘I 打开，预览读取失败可在画布中重新加载，文件不会因此从队列移除。

源文件在其他软件中编辑或替换后，可用预览标题栏的重新加载按钮更新画布和当前缩略图，也可以切换到其他素材后返回。加载时会重新核对文件身份与时间；文件正在保存或暂时缺失时会显示重试提示，不使用旧缓存冒充当前内容。此操作只更新显示，不修改源文件、处理顺序或已锁定的续跑配置。

默认在素材旁创建 `JiGuang Vision Output`。扫描整个文件夹时会自动跳过当前输出目录、旧版 `SnowLeopard Output`，以及位于扫描树内的自定义输出目录，避免把软件自己的结果再次加入队列并重复放大。长视频会按临时空间自动分段；预算允许时每段最多处理 600 个源帧，减少低分辨率视频重复初始化 AI 和编码进程，高分辨率、大倍率或低剩余空间仍会自动缩小分段。RIFE 补帧会把上一段最后一张真实处理帧作为下一段的只读上下文，并移除非最终段的重复填充尾帧，因此跨段仍能生成与整段运行相同的中间画面，不会在切点停顿或跳帧。FFmpeg 生成的提取帧和目标倍率缩放帧使用快速无损 PNG，降低逐帧压缩开销，像素保持一致且只让暂存体积增加约 13%–14%。每个分段编码成功后立即删除该段全部临时图片，包括最终分段，避免在合并、音轨处理和质量验收期间继续占用大块磁盘空间；只产生一个编码段时直接复用该段，避免短视频多一次进程启动和整文件读写。真正的多分段视频若需要保留原始音轨或媒体信息，会在同一次 FFmpeg 中完成分段合并、音轨处理、元数据复制和最终 MP4 写出，不再产生完整静音中间视频。视频 AI 超分会按实际完成帧数显示“已处理/总帧”；FFmpeg 的画面提取、目标倍率缩放、编码和成品合并/封装也会分别显示真实帧数或时长进度。所有高频事件都按约 1 个百分点合并，既避免长任务看似停滞，也不会频繁刷新；超分、目标倍率缩放和补帧阶段还会核对中间帧数量，缺帧不会进入后续编码。输出视频默认使用 Apple VideoToolbox HEVC 硬件编码，并优先直接预检真实目标分辨率；只有目标失败时才追加 720p 诊断，用来区分目标尺寸限制与硬件整体不可用。同一次批量任务中，后续同分辨率、同编码格式和同质量档的视频会复用已验证结果。Mac 界面在全部硬件候选未通过预检时会询问是否仅为本次任务改用 CPU 编码，命令行工具则保持自动回退。

批量任务会逐文件隔离故障：某张图片或某段视频读取、推理或质量验收失败，不会阻断队列中的后续素材。忠实图片会按输入顺序把相邻且输出目录相同的素材合并为一次目录级推理，每个目录组只加载一次模型和 GPU；因此同时选择多个文件夹也不会整体退化为逐张初始化，同时不会为了合并而打乱完成与提交顺序。同一输出目录的素材（包括显式选择统一输出目录的整个批次）按输入顺序切成“最多 32 张且不超过 96 MP 推理像素”的组，每组只加载一次模型，完成一组就提交一组，推理中间文件不会随批次大小无限累积；每组推理前先按 4 字节/像素估算该组在输出磁盘上的中间文件与成品体积，剩余空间不足时这一组直接以“临时空间不足”失败，不会写满磁盘。16 GB 或低 CPU 设备维持单 Real-ESRGAN 进程；至少 32 GiB 内存且 8 个活跃 CPU 的机器可在不同输出目录间最多两路并行。调度同时限制总任务数、96 MP 输出像素预算和每个输出目录单写者，超大单图独占运行，报告与成品顺序仍按输入稳定提交。2×/3× 目标倍率缩放与完整解码验收继续按“最多 32 张且不超过 96 MP”自适应分组，小图保持单进程低开销，超大图自动拆组以抑制内存峰值。若合并进程失败则自动逐文件重试，只淘汰真正有问题的输出。目录级推理进程异常退出时同样改为逐张推理，只让真正导致失败的图片失败；本次运行中重试时，这类图片会单独推理，不再拖累同组其他图片。格式转换与 EXIF 转正仍按文件独立执行；结构质量审计使用最多 4 路有界并行，但结果始终按原输入顺序提交，并在成品提交边界再次检查取消。全部成功后已处理队列会清空；部分失败后只保留失败项，主按钮同步变为“仅重试失败 N 项”，已成功结果不会重复计算。取消请求会同时传播到全部有界子处理器：先请求工具正常退出，若 2 秒后仍未结束则只强制终止对应进程；已经完整通过验收并提交的输出仍然保留，队列会缩减为精确的未完成项。

所有图片与视频都先写入输出目录内的隐藏暂存区，只有完整通过尺寸、解码和质量验收后才通过同磁盘原子重命名出现在最终文件名下；异常退出不会在 Finder 中留下看似成功的半成品。同名占用检查与重命名由 macOS 内核的排他操作一次完成：即使多个应用实例或命令行进程在同一时刻提交，只有一个能占用目标名，其余会选择 `-2`、`-3` 编号，不覆盖或删除任何既有文件。

图片和视频批次处理期间，Dock 显示本批剩余文件数（已成功和已失败项都会扣除，视频帧进度不影响数字）。批次在后台结束时显示 ✓（全部成功）或 !（失败、取消或全局错误），跳动一次并发送系统通知；回到应用后清除结果角标。首次开始批次时才请求通知授权，可在“设置 → 完成提醒”关闭“处理在后台完成时发送通知”，关闭后仍保留 Dock 提醒。通知只含状态和数量，不含文件名或路径；“退出并稍后恢复”仅清除角标。命令行运行及界面测试不请求授权、不发送通知。

处理期间应用会阻止 Mac 因空闲而自动睡眠（屏幕仍可正常熄灭）。界面以约 30 FPS 合并高频阶段进度并批量发布工具日志，完成、失败和恢复事件仍立即处理，长视频不会为每一帧创建独立的主线程刷新任务。新任务只有在原子恢复基线成功落盘后才会真正启动；增量写入失败会持续重试完整快照。用户主动取消、发生全局错误或拒绝 CPU 编码回退时，应用会先同步保存只包含未完成素材的续跑点，再显示“继续处理剩余 N 项”；原模式、设置和队列会锁定，放弃剩余任务需要确认。如果保存失败，应用会阻止再次开始并要求重试保存，避免用旧队列重复处理。用户选择“退出并稍后恢复”时还会先排空待发布的完成事件，等待当前外部工具（必要时限时强制终止）与处理 Task 都已结束后才允许应用退出；无法保存恢复点则取消退出。如果应用崩溃、系统重启，下次启动会显示恢复卡片：已经验收的输出直接保留，只把失败或尚未开始的素材放回队列。点击“恢复”只准备内存队列并保留卡片与磁盘证据；真正开始时会重新确认每个输入是可读普通文件、清理旧暂存目录，并同步写入同一任务标识的接管快照后才关闭卡片。旧会话未恢复或忽略前不能启动新任务覆盖它。恢复状态由进程级所有权锁保护，第二个进程不会迁移或清理首个进程的数据；应用包也禁止多开。正常结束与忽略会先清理记录中的暂存目录，再用 `preparing → committed` 同卷事务清理基线和 journal；任一步失败都会保留证据、列出精确路径并允许重试，即使删除中途被强制终止，下次启动也只会继续清理而不会复活任务。外置卷输入沿用相同预检与清理规则。语法未结束的最后日志半行会在读取时忽略、继续写入前精确截断；完整但缺换行的有效 JSON 仍会回放，而带换行的损坏行或语法完整但字段错误的尾行都不会被静默跳过。若基线或完整日志行因断电、同步中断或磁盘异常而损坏，应用只会归档确认无法解码的基线与日志、显示保存位置，并要求重新加入未完成源文件；普通权限或暂时读取错误保持原记录不变，避免误清理或覆盖故障证据。

处理设置会自动保存。应用使用 macOS 本地 Vision 分析当前浏览素材，判断真实照片或漫画插画并显示置信度与标签证据；GUI 分析最多一路，快速切换时取消旧请求，已开始的底层分析安全收尾后再处理下一项。推荐与预览核对同一源文件版本，刷新损坏或缺失的素材会清除旧建议；未改变文件的刷新会保留关闭建议及撤销采用的状态。建议不会上传素材，也不会未经确认修改模型。“比较忠实超分模型”启动时重新分析当前输入，对 320×320 人脸或主体局部分别执行两条候选模型；“忠实 / 生成式局部对比”对同一个 128×128 局部分别运行 Real-ESRGAN 与 VOSR，以统一 4x 尺寸并排展示。对比生成期间若源文件被替换，会拒绝旧结果并清理临时目录，允许重试。两个对比窗口都只在用户点击后修改选项，不会自动开始整图处理；CLI 抽样策略和处理参数格式不变。

模型按素材选择：真实照片可选“照片增强（锐利）”、“照片保真（自然）”或“照片快速（轻量）”；漫画、AI 插画优先选“动漫插画（细节）”；连续动画视频优先选“动漫视频（快速）”。照片增强会强化感知纹理，照片保真使用官方 Real-ESRNet MSE 权重减少 GAN 纹理臆造并优先保持结构。照片快速在 2× 使用原生 x2plus，在 3× / 4× 使用轻量的 realesr-general-wdn-x4v3（3× 先推理 4× 再以 Lanczos 缩小），细节少于照片增强，适合干净原图、批量预览和 8 GB Mac；默认模型与自动推荐保持不变。视频可以选择自动、HEVC 或 H.264 编码，并提供节省空间、均衡和高质量三档。显存分块选“自动”时，Real-ESRGAN 仅遇到内存分配错误才按 0 → 128 → 64 → 32 重试，8 GiB 及以下机器从 128 开始；手动分块不自动调整。单张、批量组及视频分段都先清理失败推理的暂存输出再重跑，最终成品仍通过完整验收后按序提交。高级设置支持 Real-ESRGAN TTA 自集成增强；它会显著变慢，适合少量重要素材。

照片有假字或塑料感时，在忠实超分检查器选择“低 AI 感预设”：自然模型、25% AI 与原图插值融合，并自动保护文字。降低 AI 强度会减少新增细节，0% 跳过神经网络，仅做原图插值。Apple Vision 只提供文字位置，不重画识别出的字符串；保护区仍可能模糊，不能恢复原图已缺失的笔画。模糊小字可能漏检，可点击“框选保护区域…”补充整块告示牌、标志或其他敏感细节；支持鼠标拖动和百分比键盘微调。手动框按当前素材文件与 SHA-256 保存，源文件改变后必须重新框选，不能跨文件套用。旧设置与旧续跑任务保持原有行为；这些选项不作用于视频或生成式重绘。局部模型/引擎对比展示未经此处融合的原始模型效果。启用后的输出名为 `-Natural-倍率x.<所选格式扩展名>`，不会覆盖已有成品。

图片的“处理方式”必须按目标选择：默认“忠实超分”尽量保持人物、文字和结构，支持 2x–4x；“生成式重绘（实验）”固定 4x，会利用随机种子创造新的可信纹理，感知观感可能更强，但并不代表恢复了真实细节。它可能改写五官、文字、标志、证件和微小物体，且当前生成式输出不保留透明度，透明或半透明区域会变为不透明；需要透明背景时请选择忠实超分。生成式输出名独立使用 `-GenAI-4x.<所选格式扩展名>`，界面在处理方式、开始操作和双引擎对比旁用文字与警示图标说明限制。相同输入和种子可复现，较大图片使用共享全局噪声的重叠分块以减少接缝。

忠实图片的“输出尺寸”可选“按倍率”（默认，保持原有 2×–4× 行为）或“适配显示器”。目标菜单先列已连接显示器当前显示模式的实际像素（不是逻辑点数），再列不重复的 4K（3840×2160）、5K（5120×2880）、6K（6016×3384）预设；已保存但断开的显示器继续按保存的像素尺寸处理。默认“填满（居中裁切）”会在画布上标出保留区域，方向与色彩规范化后先裁切再推理；“完整保留”不裁切，结果按比例落在目标范围内。系统自动选择最小够用的 2× / 4× 档（原生 4× 模型仍推理 4×），然后以 Lanczos 精确缩放；原图已覆盖目标时跳过 AI，超过 4× 时提示继续插值放大。文件名使用目标尺寸，例如 `photo-AI-3840x2160.heic` 或 `photo-AI-fit3840x2160.png`。

适配显示器 v1 只支持忠实超分，不能与照片保真处理（降低 AI 强度、自动文字保护或手动保护框）同时使用；照片保真模型本身可正常选择。任务逐张处理并保持输入提交顺序，每张需要 AI 的图片重新加载模型，暂不复用合并推理。设置中会禁用不兼容选项。

### 查看结果与设为壁纸

图片批次结束后，工作台的“队列 / 结果（N）”可以切换到本次启动期间的成功结果；原图与结果按输入顺序配对，失败项仍留在队列等待重试。清空队列不会清除结果，可单独“清除结果列表”（只移除列表，不删除文件）。结果只保存在内存中；重启后不保留，从崩溃恢复的旧输出没有原图配对，也不会加入结果列表。取消或全局错误导致批次未返回报告时，已提交输出仍由原有处理详情和续跑记录保留，不追加到对比列表。

选中结果后可在“点击切换 / 左右并排 / 滑块”之间切换，默认滑块；支持 ×1.5 缩放、适应窗口、1:1 实际像素、触控板捏合和同步平移。可按 Tab 或点击画布聚焦，聚焦时显示系统焦点环；Shift+方向键每次平移 64 点；滑块模式左右方向键每次移动 5%，辅助功能滑块以 1% 调节；点击切换模式下空格或回车切换原图和结果。未放大时滑块模式可直接拖动分隔线；放大后从把手 22 点范围内拖动调整分隔线，其余位置拖动平移。填满显示器的结果会按处理时裁切区域对齐原图，透明内容显示棋盘格。

对比工具条的“全屏”（⇧⌘F）会收起队列、检查器和处理详情，把批次进度与开始/取消操作移到自动隐藏的窗口工具栏；指针移到屏幕顶部可显示工具栏。Esc、⇧⌘F 或系统退出全屏后恢复布局。原本已处于系统全屏的窗口只切换对比布局，退出对比仍保留系统全屏。1:1 模式会按新的画布尺寸和屏幕缩放比例重新计算，缩放、平移及键盘操作与普通窗口一致。

对比使用独立的 ImageIO 分级加载管线，支持 PNG / HEIC / JPEG / AVIF 等系统可解码格式，最多两路解码、256 MiB 缓存，只绘制可见区域；原工作台的 2048 像素与 96 MiB 缓存约定不变。超出缓存预算的单图只由正在显示它的视图持有，内存压力会清除对比缓存。最大加载档位为 32768 像素，超过该边长的图片无法逐原生像素查看；8K 流畅度仍需在真实 GPU 上验收。

画布顶部和结果行右键菜单都有“设为壁纸”：主操作默认使用处理时选择且仍连接的显示器，否则使用当前窗口所在屏幕；展开菜单可指定当前、某台或全部显示器，沿用每屏现有的缩放、裁切和填充色设置。操作只影响各屏当前桌面空间（Space）。多屏设置按屏执行，若中途失败会提示，已成功的屏幕不会回滚。结果被删除或移动时提示“结果文件已不存在”，可从列表移除；不做书签找回。

两条图片路线都可选择 PNG、HEIC、JPEG，以及系统编码器支持时的 AVIF。默认仍为 PNG，旧设置与旧续跑记录保持 PNG 输出；有损格式提供“标准 / 高 / 最高”（80% / 90% / 97%）三档质量，默认“高”，并嵌入 sRGB 配置文件。PNG 直接保留通过质量闸门的暂存文件，不再次编码；JPEG 使用 `.jpg` 扩展名，确有透明或半透明像素时自动改存 PNG，不透明的 RGBA 图片仍可输出 JPEG。支持透明的格式会在编码后检查透明度，系统编码器未保留时该文件报错，不提交丢失透明度的结果。结构质量闸门始终在无损 PNG 上执行，之后才编码并完整解码验收，继续按原输入顺序原子提交。

忠实超分会在推理前把带有非 sRGB 配置文件的图片（如 Display P3 / Adobe RGB）真正转换为 sRGB，并保留 alpha，修复引擎忽略 ICC 导致的颜色偏淡；未带配置文件的图片按 sRGB 处理。生成式 PNG 保持原有源 RGB 色彩空间，有损输出前再转换为 sRGB。

应用会在保存前执行分级图片质量闸门：除尺寸和完整解码外，还以 192 像素结构指纹检查空白、异常透明、整体明暗崩坏、主体结构错位和重复网格/周期性拼块。忠实路线使用严格阈值；生成式路线允许合理创意变化，只拦截主体完全失配。手机照片的 EXIF 方向会在推理前转正并清除旧方向标记，避免竖拍图旋转。成功审计的结构、边缘、颜色误差和周期性指标会写入处理日志；失败输出会自动删除，不会作为完成文件交付。

视频合成会逐条判断音轨：AAC、ALAC、AC-3/E-AC-3 和 MP3 直接无损重封装，其他音轨才按质量档转为 AAC，避免兼容音轨被二次有损压缩。当前逐帧管线只承诺 8-bit SDR Rec.709 和恒定帧率；检测到 HDR/BT.2020、高于 8-bit、字幕轨或显著 VFR 时会在推理前明确拒绝，并提示先制作兼容副本或在增强后重新封装字幕，不会静默降级为 SDR/CFR 或丢弃字幕。视频验收覆盖分辨率、帧率、实际编码帧数、总时长、每条音轨的编码、时长与起点偏移、交替黑帧及新增长冻结；首帧亮度与首尾、四分位冻结窗口会在一个 FFmpeg 进程中并行扫描，只有发现可疑冻结才批量检查原片相同窗口，既避免把剧情静帧误报为处理故障，也减少成品完成后的等待。

“导出诊断”默认生成结构化脱敏报告：保留版本、非路径设置、工具状态/来源类别、匿名素材数量与安全错误分类，但不读取素材文件属性，也不保存文件名、绝对路径、工具命令、媒体标签或逐行日志；匿名明细最多展开 100 项，避免超大队列阻塞界面。确需深入排查时可以显式选择“完整报告”，应用会再次说明风险并要求确认；两类报告都通过带 0600 权限且无扩展 ACL 的临时文件原子替换。日志区默认复制脱敏摘要，复制完整日志也需要单独确认。长任务的底层工具输出会实时转发，内存中只保留最后 1 MiB 作为失败诊断，避免逐帧日志无限累积。

## 命令行

构建后也可以使用：

```bash
.build/release/jgv-cli version
.build/release/jgv-cli check
.build/release/jgv-cli install-generative-models /path/to/JiGuang-VOSR-CoreML.zip
.build/release/jgv-cli recommend input.jpg more-inputs.jpg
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
.build/release/jgv-cli enhance input.mp4 --scale 2 --fps-factor 2
.build/release/jgv-cli enhance input.mp4 --scale 2 --fps-factor 2 --codec hevc --video-quality high --tta
```

`image` 和 `batch-image` 的 `--fit-display` 与 `--scale` 互斥；`--display-fit fill|fit` 默认为 `fill`，需要同时指定 `--fit-display`。

## 开发与测试

```bash
./scripts/validate-project.sh
swift build --disable-sandbox -c debug -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
swift build --disable-sandbox -c release -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
.build/debug/jgv-selftest
.build/release/jgv-selftest
bash -n scripts/publish-update.sh scripts/release-version.sh scripts/build-app.sh scripts/validate-project.sh
swiftc -typecheck scripts/update-signing.swift
./scripts/release-version.sh
./scripts/test-fast-photo-download.sh
./scripts/regression-test.sh
./scripts/regression-generative.sh
./scripts/build-app.sh
./scripts/verify-release-artifacts.sh --signature ad-hoc "dist/JiGuang Vision.app" dist/JiGuang-Vision.zip
./scripts/ci-media-smoke.sh "dist/JiGuang Vision.app"
./scripts/ui-smoke-test.sh
./scripts/system-stress-test.sh quick
./scripts/package-generative-models.sh
```

`validate-project.sh` 是不依赖 AI 模型的发布前门禁：核对自动版本与 CHANGELOG 标题、Info.plist 无版本和旧更新键、正式 feed 和 32 字节 Base64 公钥，typecheck 更新签名脚本，验证模型清单、Shell 语法、GUI 驱动、预览合成、素材缓存与推荐回归、Swift 包解析与行尾空白。公钥仍为占位符时，脚本会在更新配置检查处明确失败，阻止继续发行。CI 配置保留 macOS 14/15/26 的 Debug/Release 严格构建、自检、打包与签名验证，当前 CI 停用；自托管更新由本机发布脚本执行。真实 GPU、VOSR Core ML 与 Accessibility GUI 回归仍需对应环境。

当前机器如果只安装 Apple Command Line Tools，通常不包含 XCTest/Testing 模块，因此项目提供了不依赖 Xcode 测试框架的 `jgv-selftest`。`ui-smoke-test.sh` 会启动已经打包的应用，通过 macOS Accessibility API 验证关键控件与任务设置，并真实执行“部分失败 → 仅重试失败项”、“首项完成 → 取消 → 只续跑剩余项”和“顽固外部进程忽略 TERM → 退出等待并确认 PID 消失”三条完整链路。测试实例使用独立的临时用户目录，不会读取或修改真实设置与任务恢复记录；若检测到应用已在运行则直接拒绝测试。运行前需在“系统设置 → 隐私与安全性 → 辅助功能”中授权当前终端。安装完整 Xcode 并不会改变应用功能。

长队列回归可运行 `xcrun swift scripts/workspace-longevity-test.swift <应用.app> <尚不存在的测试目录>`，生成 500 项图片夹具并按固定序列进行 150 次跨行选择；加 `--keyboard` 改用真实方向键。加 `--profile` 则使用已选定官方 Xcode 的 Instruments Time Profiler 录制 45 秒。测试须与其他原生 UI 自动化、构建和性能测试分开执行，避免焦点与负载相互影响；原始 `.trace` 含本机环境信息，不应直接公开分享。取样方法、复测波动及内存边界见 [基准记录](BENCHMARKS.md)。

性能实测与硬件基准记录见 [BENCHMARKS.md](BENCHMARKS.md)，候选模型的实测取舍见 [MODEL_EVALUATION.md](MODEL_EVALUATION.md)，当前能力与支持边界见 [PRODUCT_STATUS.md](PRODUCT_STATUS.md)。

构建结果位于 `dist/JiGuang Vision.app`，适合分发的应用压缩包为 `dist/JiGuang-Vision.zip`；生成式模型包为 `dist/JiGuang-VOSR-CoreML.zip`，发布时应与同版本应用一并上传。普通本地构建使用明确的 ad-hoc 签名；Developer ID 签名与公证需另行配置 Apple 凭据，使用 `scripts/sign-and-notarize.sh` 完成签名、公证、Stapling 与 Gatekeeper 验证。自托管更新发布步骤见上文。测试与打包脚本默认把 Swift 模块缓存放在 `/tmp` 的本地临时目录，避免 iCloud 文件提供器驱逐 `.build` 内容后让编译随机停滞；可用 `JGV_SWIFT_SCRATCH_PATH` 指定持久的本地缓存。项目若放在 iCloud 同步的“文稿”目录，文件提供器可能稍后给松散 `.app` 重新附加 FinderInfo；ZIP 已在临时目录解压并通过严格签名验证，分发时应以 ZIP 为准，`setup-macos.sh --install` 也会在复制到 `/Applications` 后清理扩展属性并重新签名。第三方版权信息见 [THIRD_PARTY_NOTICES.md](Resources/THIRD_PARTY_NOTICES.md)。
