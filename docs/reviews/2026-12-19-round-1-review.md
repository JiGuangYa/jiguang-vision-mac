# 第 1 轮评审（2026-12-19）

- 基线：`78df611`，分支 `claude/windows-v1-plan`，即 `main` 的 `071dcae`（v1.6.2 / build 152）加 Windows v1 规划文档。
- 集成分支：`claude/round-1`。合并为 #54（`13f3148`），随 v1.6.3 / build 178 发布。
- 分工：Claude 统筹和审查，Codex 实施。Codex 先做了一次全项目只读审查，原始报告见 [2026-12-19-round-1-codex-audit.md](2026-12-19-round-1-codex-audit.md)，会话 `01a28d85-b26a-7502-94c8-ee389ef81d71`。
- 本文记录核实结论、批次安排、修复提交、验证结果、发布前复审、行为变化和需要手工核对的项目。

## 核实结论

下表逐条对照当前代码。

结论分三档：
- **属实**：代码和触发场景都成立。
- **部分属实**：问题存在，但触发条件、影响或严重程度与报告不同。
- **不属实**：代码不支持该说法。

“本轮”一栏写明处理方式：修，进入某一批次；记，留作待办；不修。

| 编号 | 报告定级 | 核实 | 核实依据 | 本轮 |
| --- | --- | --- | --- | --- |
| R1-01 | 高 | 部分属实，定为中 | `UpdateInstaller.install` 交换前不重读目标应用的 build（`UpdateInstaller.swift:106-118`）。旧实例运行期间如果安装了更高版本，退出时会被暂存的旧版覆盖，这一点属实。报告里“暂存包身份绑定”那部分不构成安全边界：暂存目录和应用都在同一用户可写的位置，能改暂存包的人也能直接改应用 | 修（E） |
| R1-02 | 高 | 部分属实，定为中低 | 普通路径：`RENAME_SWAP` 失败后，暂存包已经移走并被删除，但 `readyUpdate` 没有清空（`UpdateController.swift:64-82`）。横幅会一直显示，同一 build 也不会重新下载。应用放在不支持 swap 的卷上（例如 exFAT 外置盘）时会稳定触发。管理员路径两次 `mv` 之间的窗口在同一卷上只有一次 rename 的时间，跨卷安装场景少见 | 修普通路径（E）；管理员路径记 |
| R1-03 | 高 | 属实，定为中 | `publish-update.sh:10-12` 的读取地址和写入目录各自取默认值。只覆盖其中一个时，测试发布会写进正式目录。这个脚本只有发布者自己运行；“两个发布者并发”的场景对单人发布不现实 | 修（E） |
| R1-04 | 高 | 属实，定为中 | `ToolLocator.discover()` 每次都调用 `migrateLegacyGenerativeModelsIfNeeded`（`ToolLocator.swift:35-43`）。自检、CLI `check` 和回归都可能移动真实 Application Support 里的旧版模型。只有旧目录完整、新目录不存在时才发生，效果和正常启动应用一样，但违反测试隔离 | 修（A） |
| R1-05 | 高 | 属实，定为中低 | `performInstall` 在读取安装源之前调用 `pruneSupersededBackups(keeping: nil)`（`GenerativeModelInstaller.swift:531-533`），修剪函数本身支持 `keeping`。前提是存在两份以上备份且用户选了较旧的一份；正常安装后只剩一份，所以不常见 | 修（F） |
| R1-06 | 高 | 部分属实，定为低 | 占名与 rename 之间要有第三方替换空占位文件才会覆盖，窗口是微秒级，代码注释已说明这一取舍。`fstat` 刚创建的描述符几乎不会失败 | 记 |
| R1-07 | 中 | 属实，定为中低 | 只有 `groupInputs.count > 1` 的组才进入带空间预检的 `processFaithfulImageBatch`（`FaithfulImageScheduling.swift:242-260`）。2×/3× 使用 4× 模型处理 1200 万像素照片时，每张单独成组，B3 的检查从不生效。单张中间文件约 1 GB、逐张提交，不会像 B3 那样累计到数百 GB；后果是磁盘被写满后这一张失败 | 修（B） |
| R1-08 | 中 | 属实，定为低 | 回退逐张推理前重建 `inferenceDirectory` 的 `createDirectory` 在逐文件 `do/catch` 之外（`MediaProcessor+Image.swift:225`），失败会中止整批。需要“引擎崩溃”和“目录无法重建”同时发生 | 修（B，改动很小） |
| R1-09 | 中 | 属实，定为中低 | `audioTimelineIssue` 的期望时长是 `min(输入音轨时长, output.duration)`，而 `output.duration` 是不含 #51 偏移的视频时长（`MediaProcessor+VideoAudit.swift:140`）。偏移小于 0.35 秒，或小于时长的 1% 时，容差能吸收；短视频偏移更大时，正确的成品会在最后验收失败 | 修（C） |
| R1-10 | 中 | 部分属实，定为低 | 8 帧下限是有意设计。只有 8 帧就超过用户上限的极端组合才会越界，例如 1080p60 做 4× 超分再加 4× 补帧。开放尾段依赖帧数估算 | 记（文档说明） |
| R1-11 | 中 | 属实，定为低 | CLI 对 `--expected-fps` 等参数只检查是否为正，`1e300` 会让数值转换陷阱崩溃；无法解析的 `--fps-factor` 会静默回落默认值。只影响 CLI 的异常输入 | 修（C） |
| R1-12 | 中 | 属实，定为中低 | 所有图片路径都没有读取 `preserveMetadata`。生成式 `writePNG` 无条件复制原图全部属性，包括 EXIF 和 GPS（`GenerativeImageProcessor.swift:654-658`）。CLI 的 `--strip-metadata` 对图片无效，GUI 也没有对应开关 | 修（C） |
| R1-13 | 中 | 部分属实，定为低 | `save` 在 journal 读取失败时仍会写快照并删除 journal（`ProcessingRecovery.swift:435-439`）。需要读取暂时失败而写入成功这种罕见组合 | 记 |
| R1-14 | 中 | 部分属实，定为低 | 缺字段但语法完整的 journal 行会被忽略。应用自己只会写完整的条目，只有外部改坏文件才会出现 | 记 |
| R1-15 | 中 | 部分属实，定为低 | 接管快照合并 journal 时会重新登记已清理的工作目录（`ProcessingRecovery.swift:334-336`）。需要恢复过程中先清理外置盘目录、再拔掉该盘 | 记 |
| R1-16 | 中 | 属实，定为低 | 接管预检失败时提示“重新点击恢复任务”，但这时按钮已隐藏（`AppModel+Processing.swift:49-71`） | 修（D） |
| R1-17 | 中 | 属实 | `retryFailed` 直接把 `selectedFiles` 换成失败项（`AppModel+Processing.swift:33`），失败后追加的素材会从队列消失。“仅重试失败项”菜单只检查 `canRetryFailed`，不比较当前队列 | 修（D） |
| R1-18 | 中 | 属实，定为低 | `applyChangedOutputDirectoryBoundary` 只过滤当前队列，停放的另一类队列切回来时不会重新应用边界（`AppModel+Inputs.swift:256-322`） | 修（D） |
| R1-19 | 中 | 属实 | `validationIssue` 只要任意文件留有保护框，就禁用显示器适配（`Models.swift:305`），而保护框随设置持久保存。旧素材移走后，用户在界面上无法清除 | 修（D） |
| R1-20 | 低 | 属实，定为很低 | 对比缓存以“路径、大小、修改时间”作身份。需要外部工具原子替换成大小相同、修改时间也相同的文件 | 不修 |
| R1-21 | 中 | 部分属实，已过时 | VOSR 下载入口固定打开 `releases/latest`（`AppModel.swift:359`），这一点属实；但 2026-12-05 建立的 GitHub v1.6.2 Release 已经附上 `JiGuang-VOSR-CoreML.zip`，所以链接当前可用。审查报告只看了 v1.5.0 | 发布 v1.6.3 时继续附上同一模型包；文档改为“从最新 Release 下载” |
| R1-22 | 中 | 属实，定为中低 | `publish-update.sh` 只检查 `v$version` 标签存在，不检查它是否指向 HEAD、工作树是否干净。打标签后又追加提交，会以同一版本号、更大的 build 发布 | 修（E） |
| R1-23 | 中 | 部分属实，定为低 | `build-app.sh` 先后替换 app 和 ZIP，第二步失败会留下不成对的产物。发布脚本会比对两者的版本，不会把它发出去 | 记 |
| R1-24 | 中 | 部分属实，定为低 | macOS 上 `/usr/bin/lockf` 总是存在，而且这个 Shell 安装器只是开发兼容入口 | 不修 |
| R1-25 | 低 | 属实 | `bash -n A B` 只解析 A；`find … -exec bash -n {} +` 每批也只解析第一个文件（`validate-project.sh:86,194`）。语法门禁实际漏检了大部分脚本 | 修（E） |
| R1-26 | 低 | 属实，定为很低 | 视频估时缓存只按 URL 命中 | 不修 |
| R1-27 | 中 | 属实 | 已实测：`~/Library/Preferences` 里有 189 个 `JiGuangVisionMac.SelfTest.*` 和 138 个 `jgv-selftest-calibration-*`，都是 42 字节的空 plist | 修（A） |
| R1-28 | 中 | 部分属实，另有更严重的发现 | 真实域里的 `NSWindow Frame main` 也可能是用户自己使用应用时写的，不能证明来自测试。`ui-smoke-test.sh` 设置了 `CFFIXED_USER_HOME`。**新发现，比原报告更严重**：`verify-app-runtime.sh:50-51` 只覆盖 `HOME` 就直接运行主可执行文件，传入的 `--jgv-release-launch-probe` 在源码里找不到任何处理。所以 `build-app.sh` 和 `verify-release-artifacts.sh` 每次都会启动一个完整的应用：开窗，可能抢焦点，可能读写真实偏好和恢复记录。这违反“不在前台操作”，而发布必须运行 `build-app.sh` | 修（A，发布前必须完成） |
| R1-29 | 中 | 属实，定为低 | `ui-smoke-test.sh` 会快照并恢复系统剪贴板。按当前约束这个脚本本来就不运行 | 记 |

### 上一轮未修复项

B5、RC4、I2、I3、I6、I7、V3、S5、S6 和四个理论项：Codex 判断都仍然存在，我抽查的位置与上一轮结论一致。它们的触发条件都偏窄，本轮除下面两项外继续记为待办：

- I4 与 R1-05 是同一个问题，本轮修（F）。
- I5 回滚时的提示文案，与 R1-05 同一文件，本轮顺带修（F）。

### 测试隔离补充

- `GenerativeModelInstallerSelfTests.swift:209-212` 把安装目标直接放在 `$TMPDIR` 下。安装器会在目标的父目录，也就是整个 `$TMPDIR`，创建锁文件并扫描备份名。属实，影响是 `$TMPDIR` 里遗留一个锁文件。修（F）。
- `regression-generative.sh` 默认读取真实模型目录。属实；本轮不运行它，记。

## 批次

各批互不修改同一组文件，`CHANGELOG.md` 除外：每批都在 `[Unreleased]` 段追加条目，合并时由我解决冲突。`README.md`、`PRODUCT_STATUS.md` 和 Windows 规划第 6 节在最后由文档批 G 统一更新。

| 批次 | 内容 | 主要文件 | 顺序 |
| --- | --- | --- | --- |
| A 测试隔离与启动探针 | R1-27、R1-04、R1-28 的启动探针 | `AppSettingsStore.swift`、`VideoUpscaleEstimate.swift`、`ToolLocator.swift`、`JiGuangVisionMacApp.swift`、`verify-app-runtime.sh`，以及对应的自检 | 最先单独运行：其他批次的自检要在它合并后才不留偏好文件 |
| B 批量图片空间与回退 | R1-07、R1-08 | `MediaProcessor.swift`、`FaithfulImageScheduling.swift`、`MediaProcessor+Image.swift`、`FaithfulGroupFailureSelfTests.swift` | A 之后 |
| C 视频验收、CLI 与图片元数据 | R1-09、R1-11、R1-12 | `MediaProcessor+VideoAudit.swift`、`MediaProcessor+Probe.swift`、`jgv-cli/main.swift`、`GenerativeImageProcessor.swift`，以及对应的自检 | A 之后 |
| D 队列与恢复界面状态 | R1-16、R1-17、R1-18、R1-19 | `AppModel*.swift`、`Models.swift`、`WorkspaceInspector.swift`、`ContentView.swift`；判断逻辑抽到 Core 供自检测试 | A 之后 |
| E 自动更新与发布门禁 | R1-01、R1-02 普通路径、R1-03、R1-22、R1-25 | `UpdateInstaller.swift`、`UpdateController.swift`、`UpdateSelfTests.swift`、`publish-update.sh`、`validate-project.sh`，以及新增的离线发布桩测试 | A 之后 |
| F 模型安装 | R1-05 / I4、I5，安装器自检使用独占根目录 | `GenerativeModelInstaller.swift`、`install-generative-models.sh`、`ArchiveHardeningSelfTests.swift`、`GenerativeModelInstallerSelfTests.swift` | A 之后 |
| H1 模型备份保护与发布源配对 | R2-01、R2-05、R2-08（发布前复审后追加） | `GenerativeModelInstaller.swift`、`install-generative-models.sh`、`publish-update.sh`、`publish-update-test.sh`，以及对应的自检 | A–F 合并后，三批并行 |
| H2 媒体 | R2-02、R2-03、R2-07、R2-11 | `MediaProcessor+Probe.swift`、`MediaProcessor+VideoAudit.swift`、`MediaProcessor+Image.swift`、`FaithfulImageScheduling.swift`、`Models.swift`、`VideoUpscaleEstimate.swift`，以及对应的自检 | 同上 |
| H3 测试隔离与重试浏览位置 | R2-04、R2-09、R2-10 | `regression-test.sh`、`ci-media-smoke.sh`、`build-app.sh`、`verify-release-artifacts.sh`、`AppModel+Processing.swift`、`QueueStatePlanning.swift`，以及对应的自检 | 同上 |
| G 文档同步 | 审查报告和 Windows 规划第 6 节的文档问题 | `README.md`、`PRODUCT_STATUS.md`、`docs/windows-v1/PLAN.md` | H1–H3 合并后 |

GPU 回归（`regression-test.sh`）不在 Codex 的批次里运行。合并后我在集成分支上串行运行。

## 修复清单

十批改动（A–F、复审后的 H1–H3、文档 G）都由 Codex 在独立 worktree 里实现，我审查并重跑测试后提交、合并到 `claude/round-1`。每批一个提交加一个合并提交。

| 批次 | 提交 | 合并 | 修复 | 审查中的调整 |
| --- | --- | --- | --- | --- |
| A 测试隔离与启动探针 | `4917d50` | `6c88a40` | R1-27、R1-04、R1-28 | 探针超时改为 10 秒；`lsregister -u` 只静默尝试一次 |
| B 批量图片空间与回退 | `05d4073` | `dda2fe0` | R1-07、R1-08 | 无 |
| D 队列与恢复界面状态 | `94a547d` | `14f7c23` | R1-16、R1-17、R1-18、R1-19 | 操作栏的“正在重试”提示改为按 `isRetryingFailedQueue` 判断 |
| C 视频验收、CLI 与图片元数据 | `90c5684` | `78a60ab` | R1-09、R1-11、R1-12（见下方说明） | 退回一轮：第一版让 `probe` 直接拒绝零尺寸、零帧率这类有限的退化数值，“分辨率、帧率或时长无效”的提示和诊断映射因此丢失，`jgv-cli probe` 也会出错。改为只拒绝会导致崩溃的非有限值和溢出值 |
| E 自动更新与发布门禁 | `3f9d1fc` | `f0a525a` | R1-01、R1-02 普通路径、R1-03、R1-22、R1-25 | 无 |
| F 模型安装 | `06aa693` | `dcbe479` | R1-05 / I4、I5、安装器自检独占目录 | 无 |
| H1 模型备份保护与发布源配对 | `4620715` | `9a88be3` | R2-01、R2-05、R2-08 | 无；Codex 另修了正式目录为符号链接时恢复扫描报 `ENOTDIR` 的问题，否则安装走不到修剪 |
| H2 音轨兜底时长、保真空间预检、估时数值 | `0402738` | `a3a2cfb` | R2-02、R2-03、R2-07、R2-11 | 无 |
| H3 测试脚本隔离与重试浏览位置 | `677ed32` | `6225744` | R2-04、R2-09、R2-10 | 无 |
| G 文档同步 | `8444081` | `53b33bd` | 审查报告列出的 9 处文档问题、Windows 规划第 6 节 12 处；README 和 PRODUCT_STATUS 同步 A–F、H1–H3 的行为 | 无；我抽查了写进文档的阈值和公式，均与代码一致 |

R1-12 只做了一半：图片命令现在会拒绝 `--strip-metadata`，帮助文字也注明该选项只用于视频。图片本身的写入规则没有改，生成式 PNG 仍会复制原图的 EXIF 和 GPS，GUI 也没有对应的开关。见“未修复项”。

### 验证

每一批合并前，我都在该批自己的 worktree 里重新跑了以下检查：
- 严格的 debug 和 release 构建，带 `-warnings-as-errors` 和 `-strict-concurrency=complete`；
- 两种构建的自检；
- `validate-project.sh`；
- `~/Library/Preferences` 的文件清单，运行前后对比。

| 批次 | 自检 | 另外核对的 |
| --- | --- | --- |
| A | 712/712 | 在临时 app 副本上跑 release 启动探针，0.9 秒通过，没有留下探针目录 |
| B | 718/718 | 同目录的组不会在同一波次运行，所以“尾部空间不足”这个用例的顺序是确定的 |
| D | 745/745 | 暂停、继续与 `activeRetryPlan` 的配合 |
| C | 774/774 | 亲手运行以前会崩溃或静默回落默认值的 CLI 参数，全部以退出码 1 报错 |
| E | 725/725 | 离线发布测试 12/12；在临时目录里放一个语法错误的脚本，旧门禁放行，新门禁报错并指出文件 |
| F | 765/765 | 无 |
| H1 | 842/842 | 离线发布测试 14/14 |
| H2 | 865/865 | 无 |
| H3 | 838/838 | 无 |
| G | 不适用（只改文档） | 严格构建与 `validate-project.sh` 通过 |

集成分支的检查：
- B+D 合并后 751/751；
- A–E 合并后 820/820，项目验证通过；
- A–F 合并后 834/834；
- H1–H3 合并后 877/877。

所有检查的偏好目录都没有变化。完整测试的结果见下一节。

### 集成分支完整测试

完整测试跑了两次，都是依次运行，全程 `nice -n 10`，并设置 `JGV_ISOLATED_TOOL_DISCOVERY=1`，不读用户的模型目录：
- 第一次在 A–F 合并后的 `dcbe479` 上，自检 834/834，其余步骤全部通过；
- 第二次在 H1–H3 合并后的 `6225744` 上，即发布候选，结果如下表。

| 步骤 | 结果 | 用时 |
| --- | --- | --- |
| 严格 debug / release 构建 | 通过 | 10 秒 / 31 秒 |
| debug / release 自检 | 877/877 / 877/877 | 67 秒 / 47 秒 |
| `validate-project.sh` | 通过，含离线发布测试 | 25 秒 |
| `test-fast-photo-download.sh` | 通过 | 1 秒 |
| `build-app.sh` | 通过，含新的无界面启动探针 | 55 秒 |
| `verify-release-artifacts.sh --signature ad-hoc` | 通过 | 9 秒 |
| `regression-test.sh`（GPU） | 通过 | 154 秒 |
| `ci-media-smoke.sh` | 通过 | 59 秒 |
| `system-stress-test.sh quick` | 通过 | 206 秒 |

两次运行前后都核对了以下几点：
- `~/Library/Preferences` 的文件清单没有变化；
- 真实偏好域 `com.jiguang.visionmac` 导出后逐项比对，内容没有变化；
- 以前自检留在 `$TMPDIR` 根目录的 `.jgv-vosr-install.lock`，第一次运行前移到了废纸篓，此后没有再出现；
- 进程管理自检的标记文件也没有出现在 `$TMPDIR` 根目录。

`$TMPDIR` 里新增了一些只含 `.keep-directory` 的 `TemporaryDirectory.*` 空目录。这是 Swift 工具链在每次 `swift build` 时创建的，一次什么都没改的构建也会新增 9 个，与本项目代码无关。

### 真实媒体复核 R1-09

C 批的音轨验收修复只用模拟的 ffprobe 数据测过，所以我另外用 FFmpeg 编码了一段真实视频复核：
- 声音 0–3 秒；
- 画面 1–3 秒，8 fps，即画面比声音晚 1 秒开始。

用同一文件分别运行基线 `78df611` 和集成分支（`dcbe479`，H2 合并后在 `6225744` 上又复核一次，结果相同）的 `jgv-cli interpolate --fps-factor 2`：
- **基线**：保存前报“第 1 条音轨时长漂移：应约 2.000 秒，实际 3.000 秒”，退出码 1；
- **集成分支**：退出码 0。成品画面仍从 1.000 秒开始，16 fps、32 帧、2 秒；音轨从 0 秒开始、长 3 秒，131 个包原样复制。

### 发布前复审

A–F 合并后，一个新的 Codex 会话（`01a28ddc-a9f8-7a80-a135-1e5d89bee852`）对 `78df611..dcbe479` 做了只读复审。它报告了 12 项问题，6 项定为中、6 项定为低，没有高。报告原文见 [2026-12-19-round-1-rereview.md](2026-12-19-round-1-rereview.md)。我逐条对照代码核实：

| 编号 | 报告定级 | 核实 | 依据 | 处理 |
| --- | --- | --- | --- | --- |
| R2-01 | 中 | 属实，定为低 | 修剪备份时只保护安装源，不保护正式目录。正式目录 `vosr-coreml` 是指向某份旧备份的符号链接时，现有模型校验会通过，随后那份备份被删，安装器仍报告“已安装”。需要用户手动把正式目录做成链接，应用本身不会这样做 | 修（H1） |
| R2-02 | 中 | 属实，定为中低，本轮引入 | 音轨没有单独记录时长时，`MediaProcessor+Probe.swift:96` 用容器时长兜底。C 批的新公式会把这个兜底值当成真实时长，画面晚于声音开始时会误判正确的成品，基线公式反而能通过。有明确时长时新公式正确，已用真实编码的视频复核 | 修（H2） |
| R2-03 | 中 | 属实，定为低 | 照片保真的图片（AI 强度低于 100%、开启文字保护或带手动保护框）跳过 B 批的单张空间预检。这三项默认都关闭 | 修（H2） |
| R2-04 | 中 | 属实 | 回归、媒体冒烟脚本，以及 `build-app.sh:311`、`verify-release-artifacts.sh:190` 启动的 `jgv-cli` 没有开工具发现隔离，会检查用户真实的模型目录是否存在（只做存在检查，不读写内容）。本轮的完整测试是在外部导出 `JGV_ISOLATED_TOOL_DISCOVERY=1` 后运行的，没有受影响 | 修（H3） |
| R2-05 | 中 | 属实，定为中低 | `publish-update.sh` 只比较最后一级目录名。正式目录配一个末级同名的测试 feed 时能通过门禁，会从测试地址读清单、写进正式目录 | 修（H1） |
| R2-06 | 中 | 属实，定为低 | 管理员路径在请求授权之前复核目标，授权框打开期间如果目标被换成更新的版本，授权后仍会被替换 | 记：需要用户在授权框打开期间恰好手动安装另一版本；修复要改管理员脚本，而管理员路径不弹出授权框就无法测试 |
| R2-07 | 低 | 属实，定为中低 | GUI 的视频估时（`VideoUpscaleEstimate.swift:123–151`）直接把 ffprobe 的数值转成 `Int`。加入元数据异常的视频会自动触发估时，可能导致应用崩溃 | 修（H2） |
| R2-08 | 低 | 属实，定为很低 | Shell 安装器在 `install-generative-models.sh:438` 把模型入口直接解析成物理路径，经过中间链接的备份得不到保护 | 修（H1，顺带） |
| R2-09 | 低 | 属实 | 重试结束时没有按重试计划恢复浏览位置 | 修（H3） |
| R2-10 | 低 | 属实 | 进程管理自检直接在 `$TMPDIR` 根目录建临时文件，正常结束会删除，异常终止时会留下 | 修（H3） |
| R2-11 | 低 | 属实，本轮引入 | 新的视频 CLI 自检的子进程在临时目录里运行，隔离模式下只能靠 PATH 找到 FFmpeg | 修（H2） |
| R2-12 | 低 | 属实 | 发布门禁检查的是发布当时的源码状态，`dist/` 里已有的产物没有和构建时的源码状态绑定 | 记：本轮发布在打好标签的干净提交上现场构建，构建后立即发布 |

H1–H3 由 Codex 在三个独立 worktree 里并行实现，三批改的文件互不重叠。我审查了全部改动，在每批的 worktree 里重新跑了严格构建、两种自检、项目验证和偏好目录对比（结果见上方“验证”一节的表），然后依次合并。合并时只有 `CHANGELOG.md` 冲突，两边条目我都保留了。

## 未修复项及原因

本轮核实后记为“记”或“不修”的项目，以及修复过程中新发现的剩余问题：

| 项目 | 状态 | 原因 |
| --- | --- | --- |
| R1-02 管理员路径 | 记 | 两次 `mv` 之间应用会短暂缺失。同一卷上只有一次 rename 的时间，跨卷安装少见 |
| R1-06 | 记 | 占名与 rename 之间的窗口是微秒级，需要第三方恰好替换空占位文件 |
| R1-10 | 记 | 8 帧下限是有意设计，只有极端参数组合才会越界 |
| R1-12 图片元数据 | 部分处理 | 已拒绝无效的 `--strip-metadata`。是否给图片加“去除拍摄信息和位置”的选项属于产品决定，牵涉 GUI 设置和两种引擎的写入路径，本轮不做 |
| R1-13、R1-14、R1-15 | 记 | 都需要罕见的读写失败组合，或外部改坏恢复记录 |
| R1-20、R1-24、R1-26 | 不修 | 影响很低，或在 macOS 上不会触发 |
| R1-23 | 记 | 产物不成对时，发布脚本的版本比对会拦下 |
| R1-29 | 记 | `ui-smoke-test.sh` 本来就不由我运行 |
| 上一轮的 B5、RC4、I2、I3、I6、I7、V3、S5、S6 及四个理论项 | 记 | 触发条件偏窄。I7 的解压参数调整仍是待办 |
| `regression-generative.sh` 默认读真实模型目录 | 记 | 本轮不运行它 |
| E：已装了更新版本时，“重新启动以更新”只提示原因，横幅不消失 | 记 | 直接收起横幅，下次检查会重新下载同一构建，反复循环，比现在更糟。合理的做法是让检查逻辑也比较已安装的 build，另开一批处理 |
| E：目标复核与实际交换之间仍有极短的竞态窗口，管理员授权等待期间会变长 | 记 | 需要用户在授权框打开期间恰好手动安装另一版本 |
| C：CLI 用 `%d` 显示帧数，超过 32 位有符号整数的探测值会显示错误 | 记 | 只影响显示；处理路径已有范围检查 |

| R2-06 管理员路径的复核时机 | 记 | 见“发布前复审” |
| R2-12 产物与源码状态绑定 | 记 | 见“发布前复审” |
| 界面三处文案写“同版本”模型包（`WorkspaceInspector.swift:532`、`ContentView.swift:610`、`AppModel+GenerativeModels.swift:88`） | 记 | 每个 Latest Release 都附带模型包，所以说法仍然成立；模型包本身跨版本通用，下次改界面时顺手统一 |
| 完整快照合并增量日志是尽力而为 | 记，有意设计 | 日志损坏时不能让修复用的完整快照也失败。代价是只记在日志里、内存中没有的进度可能丢失，G 已写进文档 |
| 视频估时按路径缓存素材信息、退出等待不包括估时用的 FFprobe | 记 | 影响只是估时偏差或退出时多一个短命子进程，G 已写进文档 |

R1-21 不在代码里修：v1.6.2 的 GitHub Release 已附上 `JiGuang-VOSR-CoreML.zip`，v1.6.3 继续附上同一模型包，应用里指向 `releases/latest` 的下载链接就能继续使用。

## 行为变化

用户能看到的变化：
- **自动更新**：
  - 原位置已经是相同或更新的版本时不再安装。退出时静默跳过，点“重新启动以更新”会提示“已安装相同版本，无需更新。”或“已安装更新的版本，无需更新。”；
  - 原位置不是本应用，或无法读取时，也会拒绝安装，并保留原应用和暂存包；
  - 安装失败且暂存包已被移走时，“已下载”横幅会收起，下次检查重新下载。
- **仅重试失败项**：只重试当前队列里的失败项。失败后加入的素材保留，已移除的失败项不再被加回。
- **切换媒体类型后更换输出目录**：图片队列和视频队列都会按新目录过滤。
- **适配显示器**：只检查本次要处理的图片有没有手动保护框。
- **恢复卡片**：多了“重新读取恢复记录”按钮。
- **忠实超分单张图片**：处理前先检查磁盘空间，不够时该图片记为“临时空间不足”，其余图片继续处理。照片保真的图片也会检查，估算里加上原图副本和融合中间图。
- **视频验收**：画面比声音晚开始的视频，不再在保存前误报“音轨时长漂移”。音轨没有单独记录时长时，新旧两种期望值任一符合即可。
- **视频估时**：加入元数据异常的视频时不再崩溃，该视频不计入估时；正常视频的估时不变。
- **仅重试失败项结束后**：回到重试前浏览的素材，已移出队列时显示剩余首项。
- **命令行**：
  - 数字参数严格解析，无效值不再静默使用默认值；
  - 图片命令拒绝 `--strip-metadata`；
  - `probe` 遇到非有限的帧率或时长时，报“视频的分辨率、帧率或时长无效”。
- **旧版 VOSR 模型迁移**：只有正式应用取得实例锁后才会发生。命令行和自检不再移动模型。
- **模型安装**：
  - 只在安装成功或确认已安装后清理旧备份。保护选中的安装源、正式模型目录及其解析目标、替换时归档的旧链接所依赖的备份；路径无法解析时这次不清理；
  - 应用内安装现在接受指向模型目录或 ZIP 的符号链接，Shell 脚本本来就接受；
  - 回滚提示改为说明新模型已通过校验，以及它的保留路径。

开发与发布方面的变化：
- `verify-app-runtime.sh` 改用 `--jgv-release-launch-probe`：应用在进入 SwiftUI 之前打印标记并退出，不再开窗口。
- `publish-update.sh`：
  - 测试源的远程目录和 feed 地址必须一起设置，最后一级目录名一致；正式目录和正式 feed 只能成对使用；
  - 显式设为空值时不再回落到正式源；
  - `v<版本>` 标签必须指向 HEAD，已跟踪文件必须干净；
  - 替换线上清单前，把旧的 `update.json` 原样备份到 `dist/update-backups/`。
- `validate-project.sh` 对每个 Shell 脚本单独做 `bash -n`，并运行新的离线发布测试 `publish-update-test.sh`。
- `regression-test.sh`、`ci-media-smoke.sh`、`build-app.sh` 和 `verify-release-artifacts.sh` 启动的 `jgv-cli` 都开了工具发现隔离，并清除继承的 `JGV_GENERATIVE_MODELS_DIR`。`regression-test.sh` 改用 `JGV_RESOURCES_DIR` 指向 `dist/` 里应用包的资源，所以要先运行 `build-app.sh`。
- 自检的偏好在内存中进行，不再留下 `~/Library/Preferences` 里的空 plist；模型安装自检和进程管理自检都使用独占目录。

已有数据：设置、恢复记录、实测速度、模型和已导出的文件都不需要迁移，本轮的改动不会改写它们。

## 需要手工核对

以下项目我没有运行或无法在后台验证，需要你手工核对：

- **界面驱动测试**：`scripts/ui-smoke-test.sh`、`scripts/*-test.swift` 以及会激活应用或发合成按键的脚本。按“不在前台操作”的约束我没有运行。
- **恢复卡片和队列界面**：建议在正式应用里各试一次：
  - 恢复卡片上新增的“重新读取恢复记录”按钮；
  - “仅重试失败项”之后追加和移除素材；
  - 切换图片和视频队列后更换输出目录。

  逻辑都有无界面自检覆盖，但界面本身没有人看过。
- **自动更新的实际安装**：
  - 发布时我会用隔离的旧版副本在后台确认它能收到新版本，但不会让它替换 `/Applications` 里的应用；
  - “已安装相同或更新的版本”的提示，以及管理员授权路径，需要在真实安装上核对。
- **生成式回归**：`regression-generative.sh` 要读真实模型目录，本轮没有运行。
- **私人样片**：本轮没有使用私人样片。R1-09 的音轨修复用 FFmpeg 编码的测试视频复核过（基线 `78df611` 报错，`dcbe479` 和 `6225744` 都正常输出）；如果你手上有画面晚于声音开始的真实素材，可以用它再确认一次。
