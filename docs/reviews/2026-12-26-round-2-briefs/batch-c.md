# 批次 C：系统补帧引擎、目标帧率、慢动作

学习对象：Redshift 和 CoreMLVideoUpscaler（用 VideoToolbox `VTFrameProcessor` 补帧，不用下载模型）、Flowframes 与 ALH Pro（指定输出帧率）、Topaz（慢动作）。Redshift 是非商用许可，只参考它的公开说明，不看也不复制源码。

## 现状（我已核实）

- 补帧只有 RIFE 4.6 的 2× 和 4×（`Models.swift` `validationIssue`、`WorkspaceInspector.swift` 的“帧率”一节、CLI `--fps-factor`）。
- 补帧步骤在 `processVideo` 的 `if mode.performsInterpolation` 段：PNG 目录输入、PNG 目录输出，之后是硬切保护（`replaceInterpolationFramesAtSceneCuts`）、分段首尾上下文（`interpolationChunkFramePlan`）和帧数核对。
- 我在这台 M4 上实测 `VTFrameRateConversionConfiguration`（macOS 15.4+）：可用，像素格式只有 `kCVPixelFormatType_64RGBAHalf`（RGhA），1080p 普通档约 25 ms/帧、质量档约 31 ms/帧，4K 约 105 ms/帧，不需要下载模型。SDK 头文件：`VTFrameProcessor_FrameRateConversion.h`，尺寸上限 8192×4320，`interpolationPhase` 支持任意 0–1 的相位，一次可生成多帧。
- `VTFrameProcessor` 只在主线程以外同步或异步处理都行，注意 `submissionMode`：连续帧用 sequential，跨分段或硬切后用 random。

## 目标

1. 新增补帧引擎选择：RIFE（现有，默认）和“系统引擎（快）”。
   - 系统引擎仅在 macOS 15.4 以上且 `isSupported` 时可选；不可用时界面说明原因，设置里已选但当前不可用时开始前就提示，不悄悄换引擎。
   - 作为补帧步骤的替换接入，复用现有分段上下文、硬切保护、帧数核对和验收；定义一个小的引擎协议，RIFE 与系统引擎各一个实现。
   - 像素转换要保证颜色准确：中间 8-bit sRGB PNG → RGhA → 8-bit，原始帧必须原样保留（不能经过引擎再写回）。给出原始帧前后逐像素一致的证据，以及插帧与左右帧均值的合理性数值。
   - 取消要及时生效，会话要正确结束，内存不随帧数增长。
2. 目标帧率：除 2×、4× 外，可选“到 60 fps”和“到 120 fps”（CLI `--target-fps`）。
   - 输出第 k 帧对应时间必须是 k / 目标帧率，不能靠重复或丢帧凑数；跨分段连续。
   - 24→60、25→60、30→60、23.976→59.94、29.97→59.94 都要成立（来源是 NTSC 分数帧率时，目标取 59.94 / 119.88）。
   - 系统引擎直接用任意相位。RIFE 若因命令行限制做不到某个比例，就在开始前说明并建议改用系统引擎，不要做成质量差的近似。
   - 来源帧率已不低于目标时，开始前提示，不做无意义处理。
3. 慢动作：2×、4×、8× 放慢（CLI `--slow-motion`）。帧率保持原样，时长变长。原声不适合直接拉长，成品不带音轨，界面和日志明确写出来。
4. 验收、耗时、进度、输出文件名、恢复记录、诊断都要认识新选项。文件名：系统引擎不要再叫 RIFE；RIFE 2×/4× 的文件名与现在完全一致。
5. 质量对比：在同一组合成运动素材上比较两种引擎。做法是取高帧率素材隔帧抽掉，再补回来，与真实帧算 PSNR / SSIM，并给出每帧耗时（含 PNG 编解码和纯推理分开），方便我决定以后要不要改默认。

设置放进一个新的 Codable 结构体（例如 `InterpolationSettings`），保留现有 `interpolationFactor` 字段的含义和兼容。实现放新文件。

## 与其他批次的边界

批次 A 正在改探测、提取和验收里的尺寸、帧率来源；你不要动提取命令和 `MediaProcessor+Probe.swift`。`MediaProbe.fps` 继续当作恒定的来源帧率使用。

## 验收

- 自检：帧时间计划（各种比例、跨分段拼接后总帧数和相位正确）、引擎可用性判断、文件名、旧设置解码。
- 端到端：两种引擎 × 2×/4×、目标 60 fps 的五种来源帧率、慢动作三档、含硬切素材、多分段（把分段设到最小），核对帧数、帧率、时长、音轨。
- 用匀速移动方块素材测量每帧位置，证明运动均匀、分段边界没有停顿或跳跃。
- RIFE 2×/4× 改动前后补帧输出逐帧一致。
