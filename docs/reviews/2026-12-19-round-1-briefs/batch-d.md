
# 本批：D 队列与恢复的界面状态

分支 `codex/r1-d-queue-state`，从 `claude/round-1` 切出。A 批合并后才开始本批。运行前后用 `ls ~/Library/Preferences | sort` 比较一次，确认没有新增文件。

`AppModel` 在应用目标里，`jgv-selftest` 只能导入 `JiGuangVisionCore`。所以本批的每条判断逻辑都要抽成 Core 里的纯函数或小型值类型，在自检里测试；`AppModel` 只负责调用。**不能用界面驱动或 `ui-smoke-test.sh` 验证。**

## 现状（已核实）

1. **“仅重试失败项”会丢掉后来加入的素材。**
   - `retryFailed()`（`Sources/JiGuangVisionMac/AppModel+Processing.swift:26-37`）直接执行 `selectedFiles = retryInputs`。
   - 调用入口有三个：主按钮在队列与失败项一致时显示为“仅重试失败 N 项”（`AppModel.swift:292-299`、`:326-330`）；处理详情里的按钮（`ContentView.swift:490-491`）和菜单（`JiGuangVisionMacApp.swift:246-248`）只检查 `canRetryFailed`（`AppModel+Processing.swift:22-24`），不比较当前队列。
   - 结果：用户在失败后追加的素材从队列消失；手动移除的失败项又会回来。
   - 任务结束时 `selectedFiles = report.failures.map(\.input)`（`AppModel+Processing.swift:213-214`），也会覆盖当前队列。
2. **更换输出目录不会过滤停放的另一类队列。** `applyChangedOutputDirectoryBoundary()`（`AppModel+Inputs.swift:256-288`）只用 `MediaFileDiscovery.excludingDiscoveredInputs` 过滤当前 `selectedFiles`。`swapSelectedQueue`（`:294-322`）把停放的 `ParkedMediaQueue`（定义在 `AppModel.swift:383`）换回来时，不会重新应用输出目录边界。结果：扫描得到、位于新输出目录里的软件输出，又回到另一类队列中。
3. **其他文件留下的保护框会禁用显示器适配。**
   - `ProcessingOptions.validationIssue`（`Sources/JiGuangVisionCore/Models.swift:298-307`）只要 `imageProtectionSelections` 里任何文件还有保护框，就拒绝“适配显示器”。检查器的 `displaySizingRows`（`WorkspaceInspector.swift:335-348`）同样按整个列表判断，并禁用该选项。
   - 但真正执行时按当前文件判断：`requiresPhotoFidelityProcessing(for:)`（`Models.swift:384-387`）。
   - 保护框随设置持久保存，清空队列不会清除；界面只能清除当前素材的保护框（`AppModel+PhotoFidelity.swift:20-25`）。旧素材移走后，用户无法恢复显示器适配。
4. **恢复接管预检失败时，提示用户点一个已隐藏的按钮。**
   - `beginProcessing`（`AppModel+Processing.swift:46-71`）在待恢复素材或已完成输出不存在时，提示“请重新点击‘恢复任务’刷新队列”，然后返回 `false`。
   - 这时 `isTaskConfigurationLocked` 仍为真（`AppModel.swift:271-278`），恢复卡片因此隐藏了“恢复任务”按钮（`ContentView.swift:426-432`），只剩“放弃剩余任务”。

## 目标

1. “仅重试失败项”：
   - 只重试仍在当前队列里的失败项；
   - 失败后追加的素材留在队列里，本次不处理；
   - 手动移除的失败项不会回来；
   - 重试结束后，队列等于本次仍然失败的项，加上那些没参与重试的素材，保持原有顺序。

   失败项都已不在队列里时，重试不可用。队列与失败项完全一致的普通情况下，行为与现在完全相同，包括主按钮文案。
2. 输出目录变化时，同时过滤两个停放队列里由扫描发现的素材。用户手动选择的文件仍然保留。两个方向的队列切换都要覆盖。
3. 显示器适配的冲突只看本次要处理的素材，即当前队列。其他文件的保护框不再禁用该选项，也不被删除。
   - 重新加入那张图片时，冲突和保护框照常生效。
   - 校验和界面判断用同一个 Core 函数，不要各写一份。
   - 旧设置和恢复记录里的 `imageProtectionSelections` 格式不变。
4. 接管预检失败时，界面要能让用户刷新：
   - 可以解除“已准备”的状态，重新显示“恢复任务”按钮，并让它从磁盘重新读取同一份恢复记录；
   - 也可以把提示和按钮改成一致的可执行操作。

   具体方式由你选，在报告里说明。恢复记录、已完成输出和用户设置都不能被清除或改写。

## 允许修改的文件

- `Sources/JiGuangVisionMac/AppModel.swift`
- `Sources/JiGuangVisionMac/AppModel+Processing.swift`
- `Sources/JiGuangVisionMac/AppModel+Inputs.swift`
- `Sources/JiGuangVisionMac/AppModel+Recovery.swift`
- `Sources/JiGuangVisionMac/AppModel+PhotoFidelity.swift`
- `Sources/JiGuangVisionMac/WorkspaceInspector.swift`
- `Sources/JiGuangVisionMac/ContentView.swift`：仅恢复卡片部分。
- `Sources/JiGuangVisionCore/Models.swift`：仅 `validationIssue` 相关部分。
- 新增的 Core 文件，例如 `Sources/JiGuangVisionCore/QueueStatePlanning.swift`
- 新增的自检文件，以及在 `Sources/jgv-selftest/main.swift` 里登记它的一两行
- `CHANGELOG.md`：`[Unreleased]` 段

## 验收

1. 每条目标都要有 Core 层的自检，而且在修复前失败。“修复前”可以是这样：先把旧逻辑原样搬进新函数，让检查失败，再改成新逻辑。报告里贴出失败输出。需要覆盖的情形：
   - 重试：失败后追加、失败后移除、切换媒体族、重试成功、再次失败；
   - 停放队列边界：图片和视频两个方向，真实路径与符号链接路径，手选文件保留；
   - 保护框冲突：A 有框、当前队列是 B 时允许；重新加入 A 时拒绝；
   - 恢复刷新：判断“接管预检失败后应允许重新读取”的状态函数。
2. `AppModel` 侧改动要小，只做调用和赋值。在报告里逐条说明每个界面入口（主按钮、处理详情按钮、菜单、恢复卡片）现在的行为。
3. 严格 debug 和 release 构建，两个自检全部通过，报告通过数。
4. `nice -n 10 ./scripts/validate-project.sh` 通过。

## 不要做的事

- 不启动应用，不运行任何界面驱动。
- 不改恢复存储（`ProcessingRecovery.swift`）和处理流水线。
- 不改 `JiGuangVisionMacApp.swift`。菜单入口通过 `retryFailed()` 本身的修正自然生效。
