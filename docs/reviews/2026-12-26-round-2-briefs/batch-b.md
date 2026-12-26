# 批次 B：保留字幕、字体附件与章节，支持 MKV 输出

学习对象：HandBrake（字幕直通与转换）、LosslessCut（逐轨保留）、REAL Video Enhancer 2.3.9（加入字幕编码选项）、Video2X 6.4（复制输入流元数据）。

## 现状（我已核实）

- 只要素材有字幕轨就整条拒绝：`MediaProcessor+Probe.swift` 的 `videoInputCompatibilityIssue`。
- 成品固定是 MP4：输出扩展名写死在 `processVideo` 的 `uniqueOutputURL` 调用、`MediaProcessor.suggestedOutputURL`、分段文件名和 `final.mp4`。
- 合成参数在 `videoMuxArguments`（`MediaProcessor+Video.swift`），只映射 `0:v:0` 和 `1:a?`；MP4 不兼容的音轨会转 AAC（`audioMuxPlan`）。
- 画面晚于声音开始的视频会用 `-itsoffset` 补偏移，字幕时间轴必须一起对得上。

## 目标

1. 新增“输出容器”设置：自动（默认）/ MP4 / MKV。
   - 自动：没有字幕，或字幕都能无损转成 MP4 文本字幕时用 MP4；含 ASS/SSA 样式字幕、图形字幕（PGS、VobSub、DVB）或字体附件时用 MKV。
   - 没有字幕的素材在“自动”下仍输出 MP4，成品参数与现在一致。
2. 字幕全部保留，包括语言、标题、默认和强制标记。MP4 里文本字幕转 `mov_text`；MKV 里原样复制，`mov_text` 转 SRT。MKV 带上字体附件和章节。
3. 用户强制选 MP4 而素材有 MP4 放不下的字幕时：开始前就说明哪几条放不下，处理仍可继续，不能悄悄丢；CLI 同样提示。
4. MKV 输出时音轨尽量原样复制，不必转 AAC。
5. 验收环节核对字幕轨数量、语言标记和首末条字幕时间。
6. 开关“保留字幕”默认开。
7. 恢复、同名自动编号、扫描文件夹时排除自身输出等逻辑对 `.mkv` 同样成立。

设置放进一个新的 Codable 结构体，实现放新文件（例如 `VideoContainerPlan.swift`）。

## 验收

- 自检：容器选择表、映射参数、不兼容提示文案。
- 端到端：SRT、ASS 加字体附件、双语字幕（带默认标记）、mov_text、PGS 或 DVB 图形字幕、章节、无字幕各一条，覆盖单分段和多分段，以及画面晚于声音开始的素材。用 ffprobe 核对轨道，提取字幕比对时间（误差不超过 50 ms）。
- 无字幕素材改动前后 ffprobe 参数一致。
