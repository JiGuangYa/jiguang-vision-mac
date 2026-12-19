
# 本批：H2 音轨验收、照片保真空间预检与估时数值（复审跟进）

分支 `codex/r1-h2-media`，从集成提交 `dcbe479` 切出。A–F 六批已合并，用 `git log --first-parent 78df611..HEAD` 查看。上面公共说明里“当前开发分支”一节已过时，以这里为准。

本批处理发布前复审的四项发现，原文在 `<scratchpad>/round1/rereview-report.md`，只读。

## 允许修改的文件

- `Sources/JiGuangVisionCore/MediaProcessor+Probe.swift`
- `Sources/JiGuangVisionCore/MediaProcessor+VideoAudit.swift`
- `Sources/JiGuangVisionCore/Models.swift`：仅当 `MediaProbe` 定义在这里且需要新增字段时
- `Sources/JiGuangVisionCore/VideoUpscaleEstimate.swift`
- `Sources/JiGuangVisionCore/FaithfulImageScheduling.swift`
- `Sources/JiGuangVisionCore/MediaProcessor+Image.swift`
- `Sources/JiGuangVisionCore/MediaProcessor+PhotoFidelity.swift`：仅当需要它的尺寸信息时
- `Sources/jgv-selftest/VideoTimelineSelfTests.swift`
- `Sources/jgv-selftest/VideoEstimateSelfTests.swift`
- `Sources/jgv-selftest/FaithfulGroupFailureSelfTests.swift`
- 其他已有自检文件中构造 `MediaProbe` 的地方：仅在新增字段后需要补参数时修改
- `CHANGELOG.md`

新的检查都放进已有的自检文件，不要新建文件，也不要改 `Sources/jgv-selftest/main.swift`。

## 现状（已核实）

**R2-02：音轨没有单独记录时长时，新版音轨验收可能误判正确的成品。本轮引入。**
- `MediaProcessor+Probe.swift:96`：`audioDurations = try audioStreams.map { try streamDuration($0) ?? formatDuration ?? duration }`。音轨既没有 `duration` 也没有 `tags.DURATION` 时，取容器时长。
- C 批的 `audioTimelineIssue`（`MediaProcessor+VideoAudit.swift:144` 起）用 `expected = min(inputDuration, max(0, cutoff - start))`。
- 复审举的例子：容器 11 秒，视频 1–11 秒，音轨 0–10 秒但未报告时长。新公式期望 11 秒，实际 10 秒，判为漂移。基线公式 `min(inputDuration, output.duration)` 得 10 秒，能通过。
- 有明确时长的情况，新公式是对的：我用真实编码的“画面晚 1 秒开始”视频复核过，基线失败、新版通过。

**R2-03：照片保真路径绕过单张图片的空间预检。**
- `processImage` 里 `if !options.requiresPhotoFidelityProcessing(for: input) { try preflightFaithfulImageSpace(...) }`，见 `MediaProcessor+Image.swift`。
- `requiresPhotoFidelityProcessing`（`Models.swift:385`）在 AI 强度小于 1、开启文字保护或该图有手动保护框时为真。三者默认都关闭，所以这是可选功能，但 CHANGELOG 里 B 批那条“单张图片会在创建工作目录前检查输出磁盘”对这些图片不成立。
- 保真路径会额外生成中间图片，见 `MediaProcessor+PhotoFidelity.swift` 及其调用处。`processBatchIndividually` 的批次也会走这条路径。

**R2-07：GUI 的视频估时仍有未检查的数值转换。**
- `VideoUpscaleEstimate.workload`（`VideoUpscaleEstimate.swift:123–151`）直接做 `Int(number(...))` 和 `Int((duration * fps).rounded())`。
- 值为 NaN、无穷，或超出 `Int` 范围（例如 `nb_frames` 为 `9223372036854775807`，或时长乘帧率溢出）时，运行时直接崩溃。
- 加入素材时 `selectedFiles.didSet` 会自动触发估时，不需要用户点击开始。

**R2-11：新的视频 CLI 自检依赖 PATH 才能找到工具。**
- `VideoTimelineSelfTests.swift` 约 148–199 行，子进程 `jgv-cli` 的 `currentDirectoryURL` 是临时目录。
- 自检进程设置了 `JGV_ISOLATED_TOOL_DISCOVERY=1`，隔离模式下工具只从这几处找：应用资源、`JGV_RESOURCES_DIR`、可执行文件所在目录、当前目录下的 `vendor`，以及环境变量 PATH。见 `ToolLocator.swift:105–126`。
- 如果 FFmpeg 只在工程的 `vendor/tools` 里，子进程会找不到，本该合法的检查误报缺少工具。本机能通过，是因为 PATH 里正好有 FFmpeg。

## 目标

- **R2-02**：区分“明确报告的音轨时长”和“用容器时长或视频时长兜底的估计值”。
  - 明确时长：维持 C 批的规则。
  - 兜底值：凡是基线公式 `min(inputDuration, output.duration)` 能接受的输出，或当前公式能接受的输出，都接受，即不比基线更严。起点漂移检查不变。
  - 已有的明确时长检查（提前、延后、短音轨、多音轨）全部保持通过。
- **R2-03**：照片保真的图片也在创建工作目录前做空间预检，按保真流程的实际中间文件估算。
  - 不改变默认路径（100% AI 强度、无保护）已有的估算结果。
  - 空间不足时该图片记为“临时空间不足”失败，其余图片继续处理，与 B 批一致。
- **R2-07**：估时遇到非有限值、越界值或无法表示的帧数时返回 `nil`，即不显示估时，不能崩溃。正常值的估时结果不变。
- **R2-11**：子进程 CLI 使用与父进程相同的工具位置，例如传入父进程已发现工具所在目录的绝对路径作为 `JGV_RESOURCES_DIR`，或采用等效做法。不能依赖 PATH，也不能关闭隔离。

## 验收

先写检查，在未修复的代码上运行确认失败，再修复。至少覆盖：
1. R2-02：`audioTimelineIssue` 的纯函数检查：
   - 复审例子（兜底时长、视频偏移 1 秒）判为通过；
   - 同样布局但音轨有明确的 11 秒时长、输出只有 10 秒时，仍判为漂移。
2. R2-03：可注入剩余空间的检查。分别用 AI 强度 0.25、文字保护、手动保护框三种设置，剩余空间不足时都在创建工作目录前报空间不足，其余图片继续处理。
3. R2-07：用 ffprobe 替身或可注入的 runner，返回极端 `nb_frames`、`inf`/`nan` 时长和帧率，以及溢出的乘积。修复前崩溃（可以只在子进程里验证崩溃，或用说明代替，但修复后必须有通过的检查）；修复后返回 `nil`。正常数值的结果与修复前完全一致。
4. R2-11：自检子进程在 PATH 只有 `/usr/bin:/bin` 的环境下仍能找到工具。用临时 PATH 运行一次视频时间线自检的相关部分，并报告结果。

报告修复前和修复后的输出摘录、严格构建、两种自检的通过数、`validate-project.sh` 结果，以及偏好目录前后对比。

## 不要做的事

- 不改分段规划、编码参数、帧数容差和视频时长容差。
- 不改图片输出格式、保真融合算法和分组上限。
- 不运行 GPU 回归和压力测试，由我合并后运行。

## CHANGELOG

在 `[Unreleased]` 段追加条目。B 批那条空间预检的说法修复后已成立，不用改。按公共要求写法：先写现象，再写现在的行为，最后写旧数据是否受影响。纯测试改动合并进一条“开发与测试”说明。
