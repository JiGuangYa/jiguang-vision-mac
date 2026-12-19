
# 本批：H3 脚本与自检的隔离、重试后的浏览位置（复审跟进）

分支 `codex/r1-h3-isolation`，从集成提交 `dcbe479` 切出。A–F 六批已合并，用 `git log --first-parent 78df611..HEAD` 查看。上面公共说明里“当前开发分支”一节已过时，以这里为准。

本批处理发布前复审的三项发现，原文在 `<scratchpad>/round1/rereview-report.md`，只读。

## 允许修改的文件

- `scripts/ci-media-smoke.sh`
- `scripts/regression-test.sh`
- `scripts/build-app.sh`：只改第 311 行一带的 `jgv-cli check` 调用
- `scripts/verify-release-artifacts.sh`：只改第 190 行一带的 `jgv-cli check` 调用
- `Sources/jgv-selftest/main.swift`
- `Sources/jgv-selftest/ProcessRunnerSelfTests.swift`
- `Sources/JiGuangVisionMac/AppModel+Processing.swift`
- `Sources/JiGuangVisionCore/QueueStatePlanning.swift`：仅当需要补一个可测试的小函数时
- `Sources/jgv-selftest/QueueStateSelfTests.swift`
- `CHANGELOG.md`

## 现状（已核实）

**R2-04：几个脚本启动的 CLI 仍会探测用户真实的 Application Support。**
- 只有 `jgv-selftest` 进程自己设置了 `JGV_ISOLATED_TOOL_DISCOVERY=1`，见 `Sources/jgv-selftest/main.swift:10`。
- `regression-test.sh` 和 `ci-media-smoke.sh` 直接启动的 `jgv-cli` 只设置了 `JGV_RESOURCES_DIR`。
- `build-app.sh:311` 和 `verify-release-artifacts.sh:190` 用 `env PATH="/usr/bin:/bin" … jgv-cli check`。
- 非隔离时，`ToolLocator.discover` 会把用户的正式和旧版模型目录加入候选，并做 `fileExists` 检查，见 `ToolLocator.swift:36–54`。这是读取，没有写入，但违反“测试不读写用户真实资料库”的约束。
- 另外，隔离模式下继承的 `JGV_GENERATIVE_MODELS_DIR` 仍排在候选首位。开发者如果设过它，自检也会去读那个目录。

**R2-10：进程管理自检直接在 `$TMPDIR` 根目录建文件。**
- `ProcessRunnerSelfTests.swift` 第 44、79、124、161 行一带，用 `FileManager.default.temporaryDirectory.appendingPathComponent(...)` 创建 `jgv-stubborn-ready-*`、`jgv-shutdown-pid-*`、`jgv-reuse-ready-*`、`jgv-live-output-*`。
- 正常结束时会删除，异常终止时会留在根目录。

**R2-09：重试结束后浏览位置没有按重试计划恢复。**
- `AppModel+Processing.swift:34–44` 的 `finishProcessingQueue` 只恢复了 `selectedFiles` 和 `folderDiscoveredInputPaths`。
- 重试计划算出的 `remaining.browsingURL`（`QueueStatePlanning.swift:23`）没有用上。
- 例子：失败项 A；之后追加 B、C，当前浏览 C；仅重试 A，中途暂停再继续并完成。结束后浏览位置落到 B，而不是 C。
- 跨媒体的队列切换已经正确恢复 `browsingURL`，可以对照。

## 目标

- **R2-04**：
  - `regression-test.sh` 和 `ci-media-smoke.sh` 启动的所有 `jgv-cli` 都在隔离模式下运行，例如在脚本开头 `export JGV_ISOLATED_TOOL_DISCOVERY=1`；
  - `build-app.sh` 和 `verify-release-artifacts.sh` 的 `jgv-cli check` 也加上隔离；
  - 自检进程启动时清除继承的 `JGV_GENERATIVE_MODELS_DIR`。

  先确认隔离后这些步骤依然通过，特别是 `jgv-cli check` 的退出码：VOSR 模型不在应用包内，检查需要把“未安装”当作正常状态。如果某个步骤因此失败，停下来在报告里说明，不要放宽检查。
  `regression-generative.sh` 本来就要读真实模型目录，本批不改。
- **R2-10**：这四类文件放进测试专属的子目录，用完连同子目录一起删除。测试逻辑和计时不变。
- **R2-09**：重试结束时按 `remaining.browsingURL` 恢复浏览位置；浏览的文件已不在队列里时，按现有规则回退。非重试路径不变。

## 验收

先写检查，在未修复的代码上运行确认失败，再修复。

1. R2-09：在 `QueueStateSelfTests` 里覆盖上面的例子，结束后浏览位置为 C。
   - `AppModel` 无法在自检里直接实例化时，把“结束后应浏览哪一项”抽成 Core 里的小函数来测，并让 `AppModel` 调用它。
2. R2-10：自检运行前后，`$TMPDIR` 根目录下没有新增 `jgv-stubborn-ready-*`、`jgv-shutdown-pid-*`、`jgv-reuse-ready-*`、`jgv-live-output-*`。
3. R2-04：
   - 先把 `env JGV_GENERATIVE_MODELS_DIR=/nonexistent-jgv-check .build/debug/jgv-selftest` 跑一遍，确认修复后自检不受它影响；
   - 用 `bash -n` 检查改过的脚本；
   - 说明每个改过的脚本里，有哪些 CLI 调用受影响；
   - 不运行 `regression-test.sh`、`ci-media-smoke.sh` 和 `build-app.sh`，由我合并后运行。如果能用无副作用的方式单独验证某个 CLI 调用在隔离下的退出码，例如在 `.build/debug` 下运行 `jgv-cli check`，请运行并报告。

报告修复前和修复后的输出摘录、严格构建、两种自检的通过数、`validate-project.sh` 结果，以及偏好目录前后对比。

## 不要做的事

- 不改 `ToolLocator.swift` 的发现顺序和非隔离行为。
- 不改 `regression-generative.sh`。
- 不运行 GPU 回归、媒体冒烟、打包和压力测试。

## CHANGELOG

在 `[Unreleased]` 段追加条目：浏览位置写一条用户可见的说明；脚本和自检的隔离合并成一条“开发与测试”说明。按公共要求写法：先写现象，再写现在的行为，最后写旧数据是否受影响。
