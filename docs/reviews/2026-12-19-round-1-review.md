# 第 1 轮评审（2026-12-19）

- 基线：`78df611`，分支 `claude/windows-v1-plan`，即 `main` 的 `071dcae`（v1.6.2 / build 152）加 Windows v1 规划文档。
- 集成分支：`claude/round-1`。
- 分工：Claude 统筹和审查，Codex 实施。Codex 先做了一次全项目只读审查，原始报告见 [2026-12-19-round-1-codex-audit.md](2026-12-19-round-1-codex-audit.md)，会话 `01a28d85-b26a-7502-94c8-ee389ef81d71`。
- 本文先记录核实结论和批次安排，修复完成后补充提交、行为变化和需要手工核对的项目。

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
| R1-21 | 中 | 属实 | VOSR 下载入口固定打开 `releases/latest`（`AppModel.swift:354`），模型包只在 v1.5.0 上 | 发布时随新 Release 附上模型包；文档同步 |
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

各批互不修改同一组文件，`CHANGELOG.md` 除外：每批都在 `[Unreleased]` 段追加条目，合并时由我解决冲突。`README.md` 和 `PRODUCT_STATUS.md` 由我在最后统一更新。

| 批次 | 内容 | 主要文件 | 顺序 |
| --- | --- | --- | --- |
| A 测试隔离与启动探针 | R1-27、R1-04、R1-28 的启动探针 | `AppSettingsStore.swift`、`VideoUpscaleEstimate.swift`、`ToolLocator.swift`、`JiGuangVisionMacApp.swift`、`verify-app-runtime.sh`，以及对应的自检 | 最先单独运行：其他批次的自检要在它合并后才不留偏好文件 |
| B 批量图片空间与回退 | R1-07、R1-08 | `MediaProcessor.swift`、`FaithfulImageScheduling.swift`、`MediaProcessor+Image.swift`、`FaithfulGroupFailureSelfTests.swift` | A 之后 |
| C 视频验收、CLI 与图片元数据 | R1-09、R1-11、R1-12 | `MediaProcessor+VideoAudit.swift`、`MediaProcessor+Probe.swift`、`jgv-cli/main.swift`、`GenerativeImageProcessor.swift`，以及对应的自检 | A 之后 |
| D 队列与恢复界面状态 | R1-16、R1-17、R1-18、R1-19 | `AppModel*.swift`、`Models.swift`、`WorkspaceInspector.swift`、`ContentView.swift`；判断逻辑抽到 Core 供自检测试 | A 之后 |
| E 自动更新与发布门禁 | R1-01、R1-02 普通路径、R1-03、R1-22、R1-25 | `UpdateInstaller.swift`、`UpdateController.swift`、`UpdateSelfTests.swift`、`publish-update.sh`、`validate-project.sh`，以及新增的离线发布桩测试 | A 之后 |
| F 模型安装 | R1-05 / I4、I5，安装器自检使用独占根目录 | `GenerativeModelInstaller.swift`、`install-generative-models.sh`、`ArchiveHardeningSelfTests.swift`、`GenerativeModelInstallerSelfTests.swift` | A 之后 |

GPU 回归（`regression-test.sh`）不在 Codex 的批次里运行。合并后我在集成分支上串行运行。

## 修复清单

（合并后补充。）

## 未修复项及原因

（合并后补充。）

## 行为变化

（合并后补充。）

## 需要手工核对

- `scripts/ui-smoke-test.sh`，以及会激活应用或发合成按键的界面脚本：按“不在前台操作”的约束不由我运行，留给用户手工执行，见上方 R1-28。
