
# 本批：C 视频音轨验收、CLI 参数与图片元数据选项

分支 `codex/r1-c-video-cli`，从 `claude/round-1` 切出。A 批合并后才开始本批。运行前后用 `ls ~/Library/Preferences | sort` 比较一次，确认没有新增文件。

## 现状（已核实）

1. **#51 修正了视频起点偏移，但音轨时长验收仍按未偏移的视频长度计算。**
   - 封装阶段：`videoMuxArguments`（`Sources/JiGuangVisionCore/MediaProcessor+Video.swift:968-1003`）在视频晚于容器起点时对视频输入加 `-itsoffset offset`，并用 `-t offset + outputDuration` 截止。偏移由 `muxVideoStartOffset`（`:962-966`）计算，只在有音轨且偏移大于 0.0005 秒时生效。
   - 验收阶段：`audioTimelineIssue`（`MediaProcessor+VideoAudit.swift:131-164`）用 `expectedDuration = min(输入音轨时长, output.duration)`，容差为 `max(0.35, expectedDuration × 1%)`。而 `output.duration` 优先取视频流自身时长（`MediaProcessor+Probe.swift:33-48`），不含偏移。
   - 例子：视频从 1 秒开始、持续 10 秒，音轨从 0 秒开始、持续 11 秒。正确的成品音轨长 11 秒，期望值却是 10 秒，相差 1 秒，超出容差，任务在最后验收失败。偏移小于 0.35 秒或小于时长 1% 时，容差能吸收，所以 #51 的 0.22 秒用例能通过。
   - `MediaProbe` 已有 `videoStartTime`、`containerStartTime`、`audioStreamDurations`、`audioStreamStartTimes`（`Models.swift:468-481`）。
   - 现有时间线检查在 `Sources/jgv-selftest/SettingsAndMediaSelfTests.swift:78-91`。该文件属于 A 批，本批新增检查请放在新文件里。
2. **CLI 数值参数没有完整校验。**
   - `jgv-cli/main.swift:182-208` 的 `audit-video` 只检查 `--expected-fps > 0`。`1e300` 或 `inf` 会在 `MediaProcessor+VideoAudit.swift:21` 的 `Int((inputProbe.duration * expectedFPS).rounded())` 处因数值转换陷阱崩溃。
   - `--expected-frames` 取极端负值时，`:72` 的 `abs(result.frameCount - expectedFrameCount)` 会溢出。
   - 处理命令在 `main.swift:370-395` 解析参数时，无法解析的值被静默替换：`--fps-factor` 回落为 2（`:379`），`--chunk-gb` 回落为 6（`:388`）；`--seed`、`--tile` 回落为 -1，再交给后续校验。用户拼错参数时，会生成一个并非自己要求的结果。
   - `parseClockDuration`（`MediaProcessor+Probe.swift:248` 起）对超大小时数和乘积没有上限检查。
3. **`--strip-metadata` 对图片任务无效。** CLI 对所有模式都接受该选项（`main.swift:327-331`），但图片路径都不读 `preserveMetadata`。忠实超分的输出本来就不带原图元数据；生成式的 `writePNG`（`GenerativeImageProcessor.swift:645-664`）会无条件复制原图的全部属性。GUI 只在视频模式显示元数据开关。

## 目标

1. 音轨时长按实际封装的时间轴验收。
   - 期望时长取“输入音轨时长”和“成品时间轴内这条音轨可占的区间”中较小的一个。后者由成品的容器起点、视频起点和视频时长共同决定。
   - 音轨起点漂移的检查（`> 0.25 秒`）保持不变。
   - 没有偏移的普通视频，验收结果和现在完全一致。
   - 要覆盖音轨先开始、后开始、超过视频尾部、短音轨、无偏移、多音轨。
2. CLI 数值参数：
   - 显式给出但无法解析、非有限、超出合理范围的值，一律返回明确的中文错误和非零退出码，不崩溃、不静默回落；
   - 参数缺省时的默认值不变；
   - `auditVideoOutput` 和 `parseClockDuration` 内部也要防住非有限值和溢出，不能只靠 CLI 拦截；
   - 合法命令的行为不变。
3. 图片任务（`enhance-image` 等所有图片模式）收到 `--strip-metadata` 时，CLI 明确报错，说明图片任务暂不支持该选项。这次不改变任何图片输出的元数据行为，生成式输出继续保留原图属性。视频任务的 `--strip-metadata` 行为不变。CLI 帮助文字同步说明该选项仅用于视频。

## 允许修改的文件

- `Sources/JiGuangVisionCore/MediaProcessor+VideoAudit.swift`
- `Sources/JiGuangVisionCore/MediaProcessor+Probe.swift`
- `Sources/jgv-cli/main.swift`
- 新增自检文件，例如 `Sources/jgv-selftest/VideoTimelineSelfTests.swift`，以及在 `Sources/jgv-selftest/main.swift` 里登记它的一两行
- `CHANGELOG.md`：`[Unreleased]` 段

## 验收

1. 新增 `audioTimelineIssue` 的纯函数检查，用合成的 `MediaProbe` 覆盖上面列出的情形。其中“视频 1 秒起、音轨 0 秒起持续 11 秒”的正确成品必须在修复前失败、修复后通过；真正漂移的成品仍要被识别。
2. 端到端检查不用 GPU：
   - 用 FFmpeg `lavfi` 生成一段视频晚于音轨 1 秒开始的 CFR 源片，再用与 `videoMuxArguments` 相同的参数把重新编码的视频与原音轨封装成“成品”。
   - 对这一对文件运行 `.build/debug/jgv-cli audit-video`，修复前失败、修复后通过。
   - 夹具放在临时目录，命令和输出摘录写进报告。如果放进自检，需要 FFmpeg 时，参照现有自检的跳过方式。
3. CLI 参数：用子进程运行 `.build/debug/jgv-cli`，覆盖以下情形，断言退出码非零、错误文案明确、进程不是被信号终止：
   - `audit-video` 的 `--expected-fps inf`、`--expected-fps 1e300`、`--expected-frames -9223372036854775808`；
   - `--fps-factor abc`、`--chunk-gb abc`；
   - 图片任务加 `--strip-metadata`。

   其中崩溃类用例要在修复前确认它确实崩溃。
4. 严格 debug 和 release 构建，两个自检全部通过，报告通过数。
5. `nice -n 10 ./scripts/validate-project.sh` 通过。

## 不要做的事

- 不改分段、补帧、编码和封装参数，只改验收和参数解析。
- 不改图片输出的元数据写入，不改 GUI。
- 不运行 `regression-test.sh` 和任何 GPU 推理。
