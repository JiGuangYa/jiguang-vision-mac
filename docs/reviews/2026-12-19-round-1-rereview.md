# JiGuang Vision 第 1 轮集成复审报告

- **审查基线** `78df611`
- **审查目标** `dcbe479`（detached HEAD）
- **审查范围** 六个批次的集成差异，共 39 个文件，含两份评审文档。

本次发现 **12 项问题，6 项中、6 项低，未发现高等级问题**。其中最值得在发布前处理的是模型备份误删、视频验收回归、忠实超分空间预检遗漏以及测试隔离不完整。

已经排除上一轮明确决定“记”或“不修”、且本轮没有加重的问题。以下结论均来自源码、脚本和提交差异的静态复核。

为便于阅读，文件位置使用以下目录缩写。

| 缩写 | 目录 |
|---|---|
| `C/` | `Sources/JiGuangVisionCore/` |
| `M/` | `Sources/JiGuangVisionMac/` |
| `T/` | `Sources/jgv-selftest/` |
| `CLI/` | `Sources/jgv-cli/` |
| `S/` | `scripts/` |

---

## 一、中等级问题

### R2-01　中 · VOSR 清理备份可能破坏正在使用的正式模型

**位置**

- `C/GenerativeModelInstaller.swift:564,572–590,1248–1273`
- `C/DurableFileSystem.swift:404–413,431`
- `S/install-generative-models.sh:99–103,305,335–340,446–450`

**问题**

安装器保护了用户选择的安装源及其链接链路，却遗漏了正式安装目标自身依赖的备份。清理后可能返回“模型已安装”，实际模型已经无法访问。

**触发场景**

1. 模型目录中存在两份名称符合规则的备份 B1、B2，B2 较新。
2. 正式目录 `vosr-coreml` 是指向 B1 的符号链接，B1 中的模型完整有效。
3. 用户选择另一个目录中的有效模型 ZIP 进行安装。
4. 安装器确认现有模型完整，随后清理备份。

**证据**

Swift 版建立的保护集合为：

```swift
let protectedSources = [
    source, resolvedSource,
    bundleRoot, bundleRoot.resolvingSymlinksInPath()
]
```

其中没有 `destination`。

`validateBundle(destination)` 通过 `DurableFileSystem.walkTree` 遍历，后者使用 `FTS_COMFOLLOW`，允许根目录本身是符号链接。因此 B1 可以通过现有模型校验。

随后执行：

```swift
Self.pruneSupersededBackups(
    in: destinationParent,
    keeping: nil,
    protecting: protectedSources
)
```

清理函数保留最新的 B2，删除未受保护的 B1。正式链接随即失效，函数仍返回 `wasAlreadyInstalled: true`。

Shell 版的 `find -H`、`pending` 保护集合和已安装分支具有相同问题。

**是否由本轮引入：加重。** 基线也可能误删目标依赖的备份，但清理发生在目标验证之前。本轮调整顺序后，新增了校验成功、随后破坏目标并报告成功的路径。

---

### R2-02　中 · 缺少独立时长的音轨可能被新版验收误拒

**位置**

- `C/MediaProcessor+Probe.swift:75–82,96–97`
- `C/MediaProcessor+VideoAudit.swift:148–176`
- `C/MediaProcessor+Video.swift:774–776,878–889,962–965,988–990`
- `T/VideoTimelineSelfTests.swift:14–44`

**问题**

新版时间线计算正确处理了视频起点偏移，但仍把容器总时长当作音轨的明确时长使用。部分原本能够通过验收的正确输出会失败。

**触发场景**

假设输入探测结果如下。

| 项目 | 起点 | 时长 |
|---|---:|---:|
| 容器 | 0 秒 | 11 秒 |
| 视频 | 1 秒 | 10 秒 |
| 音轨 | 0 秒 | 实际 10 秒，未报告独立时长 |

音轨既没有 `duration`，也没有 `tags.DURATION`。输出 MP4 正确保留了全部 10 秒音频，并明确报告音轨时长。

**证据**

探测代码使用：

```swift
try streamDuration($0) ?? formatDuration ?? duration
```

因而输入音轨被记录为 11 秒。

新版验收计算：

```swift
let cutoff = muxVideoStartOffset(for: output) + output.duration
let expectedDuration = min(inputDuration, max(0, cutoff - start))
```

代入上述数值，期望音轨为 11 秒，实际为 10 秒，差值超过 0.35 秒容差。

基线的 `min(inputDuration, output.duration)` 在此例中得到 10 秒，可以通过。

实际复用参数中的 `-t 11` 只规定截止点，无法延长原本只有 10 秒的音轨。验收又位于 `commitValidatedOutput` 之前，因此整个处理任务会在最后阶段失败。

新增自检覆盖了明确时长的提前、延后、短音轨和多音轨，没有覆盖时长来源缺失的组合。

**是否由本轮引入：是。** R1-09 的主要修复方向正确，但容器时长估算与真实音轨时长仍需区分。

上述数值路径可以静态确认，具体媒体封装的实际 FFprobe 输出尚未实测。

---

### R2-03　中 · 低 AI 强度和文字保护仍然绕过单张图片空间预检

**位置**

- `C/MediaProcessor+Image.swift:579–599,663–688`
- `C/MediaProcessor.swift:181–202,311–327`
- `C/Models.swift:385–388`
- `C/FaithfulImageScheduling.swift:242–260,536–545`
- `C/MediaProcessor+PhotoFidelity.swift:4–12,27–38`
- `CHANGELOG.md:9`

**问题**

B 批新增的单张空间预检明确排除了需要保真融合的图片，仍未覆盖全部忠实超分路径。

**触发场景**

处理一张 4000×3000 图片，选择照片保真模型、2× 输出、25% AI 强度或文字保护，输出磁盘只剩 100 MB。

也可由同类图片在批次中单独成组触发。

**证据**

`processImage` 中的新增判断为：

```swift
if !options.requiresPhotoFidelityProcessing(for: input) {
    try preflightFaithfulImageSpace(
        inputs: [input], options: options,
        outputDirectory: outputDirectory
    )
}
```

而 `requiresPhotoFidelityProcessing` 在以下任一条件成立时返回 `true`：

- AI 强度小于 100%。
- 开启自动文字保护。
- 当前图片有手动保护框。

这类图片随后仍会创建工作目录、复制冻结源文件并生成中间图片。例中的最终图片为 48 MP，可以通过保真融合的 96 MP 内存限制，但所选模型执行原生 4× 推理，中间图片达到 192 MP。

`PhotoFidelityProcessor.swift:176–190` 的检查仅约束像素数量，没有检查磁盘容量。

另外，AI 强度为零的整个批次也会通过 `processBatchIndividually` 进入此路径。

**是否由本轮引入：否。** 属于 R1-07 未覆盖完整。当前行为与 `CHANGELOG.md:9` 的描述不一致。

---

### R2-04　中 · 媒体回归和打包检查仍会探测真实 Application Support

**位置**

- `C/ToolLocator.swift:24–25,36–54,66,94–100`
- `C/MediaProcessor.swift:261–266`
- `T/main.swift:10`
- `CLI/main.swift:64–71,290–291`
- `S/ci-media-smoke.sh:132,141–154`
- `S/regression-test.sh:55,63,223–227`
- `S/build-app.sh:311`
- `S/verify-release-artifacts.sh:190`

**问题**

A 批隔离了自检进程，但几个独立启动 CLI 的脚本没有开启相同隔离。即使只执行普通图片处理或工具检查，仍会访问用户模型目录。

**触发场景**

在没有预先设置隔离环境变量的终端中运行媒体冒烟、GPU 回归或打包产物检查。

**证据**

自检入口执行：

```swift
setenv("JGV_ISOLATED_TOOL_DISCOVERY", "1", 1)
```

这一设置仅影响该进程及其后代。`regression-test.sh` 先执行自检，随后由原 Shell 启动独立 CLI，后者不会继承自检修改的环境。

`ci-media-smoke.sh` 只提供 `JGV_RESOURCES_DIR`。打包检查只覆盖 `PATH`。

这些入口最终调用 `ToolLocator.discover()`，其隔离条件为：

```swift
let isolated =
    environment["JGV_ISOLATED_TOOL_DISCOVERY"] == "1"
    || !smokeRoot.isEmpty
```

普通分支仍把正式和旧版 Application Support 模型目录加入候选集合，并通过 `fileExists` 检查具体模型子目录。`jgv-cli check` 还可能打印真实模型路径。

此外，即使开启隔离，继承的 `JGV_GENERATIVE_MODELS_DIR` 仍优先加入候选集合。如果开发者此前配置了真实模型目录，自检也可能探测该目录。

**是否由本轮引入：否。** R1-04 中的迁移写入已经消除，剩余问题是读取隔离不完整。本次没有发现上述 CLI 路径仍会主动迁移模型。

---

### R2-05　中 · 发布源门禁仍允许读取测试清单、写入正式目录

**位置**

- `S/publish-update.sh:10–12,21–30,63–78,95–104`
- `S/publish-update-test.sh:155–163,174–190`

**问题**

发布脚本要求两个变量同时设置，但仅比较末级目录名。同名目录位于不同上级路径或不同服务器时，仍可能混用生产和测试环境。

**触发场景**

以下为静态分析使用的配置示例，未执行。

```sh
UPDATE_REMOTE_DIR=/var/www/updates/vision
UPDATE_FEED_URL=https://apps.jiguang.fun/updates/test/vision/update.json
```

保持默认 SSH 目标，测试地址返回 HTTP 404。

**证据**

门禁检查为：

```sh
directory_name="${remote_dir##*/}"
```

随后要求：

```sh
"$directory_name" == "${feed_dir##*/}"
```

示例中的两个末级目录均为 `vision`，因此能够通过。

后续执行顺序为：

1. 使用测试 URL 读取清单。
2. 404 被解释为已发布 build 为零。
3. 跳过旧清单备份。
4. 使用正式 SSH 目标和正式目录上传 ZIP、替换清单。
5. 最后才从测试 URL 回读验证。

即使最后一步报告失败，生产清单也可能已经被替换。

离线桩测试覆盖了单边配置、末级目录不一致和正常测试源，没有覆盖正式目录与其他同名 feed 的组合。

**是否由本轮引入：否。** 属于 R1-03 的剩余风险。用户指定的 `vision-e2e` 两个变量正确配对时可以通过现有门禁。

---

### R2-06　中 · 管理员授权等待期间仍可能覆盖较新的应用

**位置**

- `C/UpdateInstaller.swift:126–140,144–159,165–177`
- `M/UpdateController.swift:64–82`
- `T/UpdateSelfTests.swift:139–174`

**问题**

安装目标复核发生在管理员授权之前。如果用户等待授权期间目标应用被其他安装操作替换，实际执行替换时不会重新比较 build。

**触发场景**

1. 正在运行 build 152，暂存更新为 153。
2. 点击重启更新，目标属于 root，进入管理员授权流程。
3. 授权对话框等待期间，独立安装操作将原位置应用更新到 154。
4. 用户完成授权。

**证据**

管理员路径首先执行：

```swift
try validateTarget(appURL, for: update)
```

之后才构造包含 `mv` 操作的命令，并通过 `with administrator privileges` 请求授权。

授权完成后，命令没有重新读取目标 Info.plist，仍会将 153 放到正式位置并清除原目标。

普通安装路径在目标复核和 `renamex_np` 之间也存在搬运暂存应用的间隔，跨卷时该间隔可能更长。

现有 `checkInstallTargets` 自检模拟的是进入 `install` 前目标已经被替换，没有覆盖复核通过后、实际替换前的变化。

**是否由本轮引入：否。** R1-01 已解决常规旧实例覆盖问题，仍留有上述竞态。这里涉及第一次修改目标之前的版本判断，与上一轮决定记录的管理员两次 `mv` 之间的应用缺失窗口不同。

---

## 二、低等级问题

### R2-07　低 · 视频估时仍有未经检查的数值转换

**位置**

- `C/VideoUpscaleEstimate.swift:123–151`
- `M/AppModel.swift:27–32`
- `M/AppModel+VideoEstimate.swift:8–28`

**问题**

C 批加固了主视频探针，GUI 的处理前估时仍使用独立的 FFprobe 解析和直接整数转换，极端元数据可能触发 Swift 运行时错误。

**触发场景**

在视频超分或视频增强模式下加入一个返回以下字段的素材：

```json
{"nb_frames": "9223372036854775807"}
```

或者没有明确帧数，时长与帧率的乘积超过 `Int.max`。

**证据**

估时代码仍然执行：

```swift
let reportedFrames = Int(number(stream["nb_frames"]) ?? 0)
```

以及：

```swift
let frames = reportedFrames > 0
    ? reportedFrames
    : Int((duration * fps).rounded())
```

`number` 先转换为 `Double`。上述整数字符串转换为双精度浮点数后会舍入到 `2^63`，超出 64 位有符号整数上限。

加入素材会通过 `selectedFiles.didSet` 自动启动估时，不需要用户点击开始。此路径没有经过新版 `roundedFrameCount` 的安全转换。

**是否由本轮引入：否。** 属于数值防护覆盖范围的遗漏。

**待核实**：整数转换风险可以从代码确定，尚未验证真实媒体能否使当前打包版本的 FFprobe 返回这些极端字段。

---

### R2-08　低 · Shell 模型安装器可能删除包内链接依赖的中间备份

**位置**

- `S/install-generative-models.sh:289–320,335–340,425–448`
- `T/ArchiveHardeningSelfTests.swift:651–677`

**问题**

Shell 安装器能够保护用户直接选择的链接，但选择外层模型包目录时，内部发现的模型入口会过早转换为物理路径，丢失中间链接信息。

**触发场景**

目录结构如下：

```text
/package/models/vosr-coreml
    → 旧备份 B1/bridge
    → /external/完整模型目录
```

用户选择 `/package`，另有更新的备份 B2，正式模型已经有效。

**证据**

发现模型目录后立即执行：

```sh
bundle_root="$(cd -P -- "$candidate" && pwd -P)"
```

此时 `bundle_root` 已成为 `/external/完整模型目录`。

清理时只从以下路径追溯：

```sh
pending=("$selected" "$resolved" "$bundle_root")
```

其中没有原始的 `$candidate`。因此位于 B1 的 `bridge` 无法进入保护集合，B1 可以被删除，导致用户选择的外层模型包失效。

Swift 版同时保留 `bundleRoot` 和解析后的路径，在这一场景中的处理更完整。

**是否由本轮引入：否。** F 批对 Shell 安装源链接的保护仍有遗漏。

---

### R2-09　低 · 暂停后恢复重试队列时丢失原浏览位置

**位置**

- `C/QueueStatePlanning.swift:18–24,79–85`
- `M/AppModel+Processing.swift:34–43`
- `M/AppModel+Recovery.swift:247–249,331–335`
- `M/AppModel+Inputs.swift:302–317`
- `M/AppModel.swift:27–32`

**问题**

重试计划保存并计算了浏览位置，但重试结束时 `AppModel` 只恢复文件列表和目录扫描标记，没有应用计划计算出的 `browsingURL`。

**触发场景**

1. 图片 A 处理失败。
2. 追加图片 B、C，当前浏览 C。
3. 选择“仅重试失败项”，在 A 完成前取消。
4. 继续处理并成功完成 A，或者确认放弃 A。

**证据**

暂停时 `selectedFiles` 被更新为仅包含 A 的剩余队列，`reconcileBrowsingSelection` 将浏览位置调整到 A。

重试计划的 `remainingQueue` 正确返回 `[B,C]`，其中保留的浏览位置为 C。

但 `finishProcessingQueue` 只执行：

```swift
selectedFiles = remaining.files
folderDiscoveredInputPaths = remaining.folderDiscoveredInputPaths
```

此时浏览位置按照旧队列 `[A]` 中的索引零回退到 B。跨媒体队列切换代码则明确执行了 `browsingURL = incoming.browsingURL`。

**是否由本轮引入：否。** 原有重试流程还会丢失追加素材，本轮已修复素材保留，浏览状态恢复仍不完整。未发现此路径导致文件或处理结果丢失。

---

### R2-10　低 · 进程管理自检仍直接在 `$TMPDIR` 根目录写文件

**位置**

- `T/ProcessRunnerSelfTests.swift:44–54,76,79–94,121,124–134,157,161–183`
- `S/regression-test.sh:52–55`

**问题**

F 批已经隔离模型安装器自检，但其他自检仍把部分临时文件直接放在共享临时目录根部。

**触发场景**

直接执行 `jgv-selftest`，或者由没有重新设置 `TMPDIR` 的 `regression-test.sh` 调用自检，在进程管理用例运行过程中发生异常终止。

**证据**

以下四类文件直接通过 `FileManager.default.temporaryDirectory.appendingPathComponent(...)` 创建：

- `jgv-stubborn-ready-*`
- `jgv-shutdown-pid-*`
- `jgv-reuse-ready-*`
- `jgv-live-output-*`

前三类由子进程 Shell 重定向写入，最后一类通过 `FileManager.createFile` 创建。

代码在正常执行结束时分别删除文件，但没有将这些文件统一放入测试独占子目录。异常终止可能留下残余文件。

**是否由本轮引入：否。** 与已修复的安装锁遗留及扫描整个临时目录问题不同，此处影响仅限自检自身创建的 UUID 文件。

---

### R2-11　低 · 新增视频 CLI 自检可能找不到父进程已经发现的工具

**位置**

- `T/VideoTimelineSelfTests.swift:148–163,190–199`
- `T/main.swift:10`
- `C/ToolLocator.swift:32–34,105–126`

**问题**

父自检进程发现 FFmpeg 和 FFprobe 后，子 CLI 改变工作目录，却没有显式传递父进程所使用的工具位置，可能导致自检误失败。

**触发场景**

FFmpeg 和 FFprobe 可以从工程的 `vendor/tools` 找到，但不在 `PATH` 和可执行文件旁边，也没有设置绝对路径的 `JGV_RESOURCES_DIR`。

**证据**

父进程执行：

```swift
let tools = ToolLocator.discover()
```

确认工具存在后生成视频夹具。随后子进程执行：

```swift
child.currentDirectoryURL = directory
```

这里的 `directory` 是新建的临时目录。

隔离模式下，工具发现会使用当前目录下的 `vendor`，并跳过若干非隔离搜索路径。子进程继承了隔离开关，却无法从原工程工作目录查找工具。

结果可能表现为夹具生成成功，合法的 `audit-video` 自检反而报告缺少 FFmpeg/FFprobe。

**是否由本轮引入：是。** 属于 A 批隔离行为与 C 批新增子进程测试的组合问题。正常从绝对 `PATH` 找到工具的环境不受影响。

---

### R2-12　低 · 发布时的清洁检查不能证明现有产物来自干净源码

**位置**

- `S/build-app.sh:14–16,126–142,294–300`
- `S/release-version.sh:12–23`
- `S/publish-update.sh:37–59`

**问题**

发布门禁验证发布时的标签和工作树状态，但已经生成的 app 与 ZIP 没有绑定构建时的源码状态。仍可能发布包含未提交修改的产物。

**触发场景**

1. 为当前 HEAD 创建正确版本标签。
2. 临时修改一个已跟踪 Swift 文件。
3. 使用修改后的源码构建应用及 ZIP。
4. 还原该 Swift 文件，不重新构建。
5. 执行发布。

**证据**

`build-app.sh` 从 `release-version.sh` 获取版本和 build，随后直接构建、签名、打包。版本和 build 均不会因未提交的源码修改而自动变化。

发布脚本检查：

```sh
git -C "$project_dir" diff --quiet
git -C "$project_dir" diff --cached --quiet
```

该检查只能观察第五步的源码状态。

产物本身通过相同版本、相同 build 和有效 ad-hoc 签名检查后，仍会继续进入发布流程。现有代码没有记录或核对构建时的工作树状态。

**是否由本轮引入：否。** E 批已经正确解决 R1-22 中发布当下的标签和工作树检查，这里是构建与发布之间仍然存在的来源一致性缺口。

---

## 三、检查过、确认没有问题

以下项目均为静态检查结论。

| 检查重点 | 结论 |
|---|---|
| 六批合并 | 第一父提交顺序为 A、B、D、C、E、F，未发现批次源码在合并时被意外覆盖。 |
| 自检注册 | `T/main.swift:81–105` 已保留原有自检，并注册隔离、队列、视频时间线、图片分组、更新和安装器相关测试。 |
| CHANGELOG | `[Unreleased]` 保留六批修改条目，未发现合并冲突残留或整批条目丢失。 |
| 偏好存储 | 设置和速度校准自检已改用内存后端，未发现原先创建大量真实 UserDefaults suite 的路径仍被调用。 |
| 工具发现与迁移 | `ToolLocator.discover` 已移除主动迁移，正常 GUI 在持有实例租约后才执行旧模型迁移。 |
| 普通图片空间预检 | 默认 100% AI 强度且无保护的单张、显示器适配、超大单张组和第 33 张尾组均已接入空间预检。 |
| 图片逐张回退 | `MediaProcessor+Image.swift:209–244` 的目录重建失败会记录待重试图片失败，取消和必须中断整批的错误仍继续传播。 |
| 已知时长的音轨验收 | 视频延后 1 秒、音轨完整 11 秒，以及音轨延后 2 秒、实际可用 8 秒的计算均正确。 |
| CLI 正常输入 | README 所列常规倍率、模型、显示器参数、补帧倍率、默认值和视频验收命令未发现解析回归。 |
| 图片元数据参数 | 按 CLI 规定的参数位置传入 `--strip-metadata` 时，图片处理及图片对比、验收命令会明确拒绝，视频选项保持可用。 |
| 队列切换 | 图片和视频停放队列分别保存，输出目录变化会过滤两类队列中的扫描素材，并保留手动选择的素材。 |
| 仅重试失败项 | 重试输入按当前队列与失败项取交集，已移除项不会重新加入，追加素材及再次失败项能够按原顺序保留。 |
| 暂停与恢复 | 活动任务只记录实际执行的输入，恢复接管仍先检查输入与已有输出，再清理暂存、持久化接管快照。 |
| 恢复卡片 | 接管预检失败后的重新读取入口已经接通，并核对任务标识、模式和处理设置。 |
| 显示器保护框冲突 | 执行副本会移除当前输入无关的保护框，原始设置与恢复记录中的保护框保持完整。 |
| 更新下载与暂存 | 长度、签名、应用标识、构建号、代码签名及按需 Team ID 检查仍在正常链路中。 |
| 更新退出与重启 | 普通退出安装、手动重启安装和管理员授权分支仍然存在，目标已提前换成相同或更高 build 时会拒绝替换。 |
| 更新失败状态 | 暂存包已消耗时 `readyAfterInstallFailure` 返回 `nil`，能够撤下横幅并允许重新下载。 |
| 正常模型安装与回滚 | 新安装、原子交换、安装后复核和回滚仍在目标锁内完成，备份持久化失败时的提示已正确区分模型内容与归档失败。 |
| 安装器自检隔离 | 原先直接使用共享临时目录作为安装目标父目录的用例已改为独占目录。 |
| 测试源标准配置 | 同时指定 `/var/www/updates/vision-e2e` 和 `https://apps.jiguang.fun/updates/vision-e2e/update.json` 能够通过现有门禁。 |
| 标签门禁 | `^{commit}` 可以解析附注标签和轻量标签，检查覆盖 HEAD、已暂存及未暂存的跟踪文件修改。 |
| 旧更新清单备份 | HTTP 200 路径在上传前保留原始清单字节，备份失败时中止发布。 |
| 项目验证脚本 | `validate-project.sh:21–24` 已逐个文件执行语法检查，`:91` 已接入离线发布桩测试。 |
| 无界面启动探针 | `JiGuangVisionMacApp.swift:218–229` 在创建 SwiftUI 应用、委托和实例租约之前返回，未发现需要激活界面的调用。 |
| 探针与打包组合 | `build-app.sh:294–312` 在解压验签后调用探针，验证脚本检查退出码、超时、动态链接错误及独立标准输出标记，静态上没有发现 ad-hoc 签名专属阻断。 |
| 差异格式 | `git diff --check 78df611..HEAD` 未报告错误。 |

另需说明，当前集成 HEAD 没有直接指向它的发行标签。按现有门禁直接发布会被拒绝，符合本轮设计。按 README 为最终发行提交建立匹配标签后，静态上未发现该检查与正常发布顺序冲突。

---

## 四、没能检查到的范围

本次严格遵守只读复审要求，以下项目没有进行运行时验证。

- Swift 6 Debug、Release 编译、严格并发检查和完整自检。
- 真实 GPU、FFmpeg、RIFE、Core ML 推理及媒体验收。
- ad-hoc release 包在目标 macOS 上的实际启动成功率、冷启动耗时和动态链接行为。
- 管理员授权、跨卷替换、文件系统并发修改及取消边界的实际时序。
- 真实 Application Support、偏好域、`~/Library/Preferences` 和 `$TMPDIR` 的运行前后差异。
- 发布桩脚本实际执行、远程更新源、服务器权限、钥匙串及正式发布流程。
- 图形界面、窗口焦点、辅助功能及恢复卡片的实际交互。

未操作应用界面，未读取私人样片，未连接更新服务器，未修改工程文件。首次使用系统 Git 包装入口时，系统工具尝试创建临时缓存，被只读沙箱拒绝，后续直接使用 Command Line Tools 中的 Git 完成读取。

## 五、复审结论

**建议优先修复 R2-01 至 R2-06，再进入正式发布验证。**

六批合并本身没有发现明显的代码冲突或注册遗漏。当前主要风险集中在单独执行路径、缺失元数据、符号链接依赖以及不同进程之间的隔离边界。尤其是 R2-01 和 R2-02，分别可能造成模型安装虚假成功和正确视频在最终验收时被拒绝，建议作为本轮集成回归优先处理。