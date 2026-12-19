
# 本批：全项目只读审查

本次运行在 `-s read-only` 沙箱里，**只读代码、不改任何文件**。不要尝试构建或运行测试（沙箱不允许写入，SwiftPM 会失败），也不要运行任何会启动应用、联网或写磁盘的命令。可以用 `rg`、`sed -n`、`git log`、`git show`、`git blame` 这类只读命令。

## 目的

为下一轮修复排批次提供依据。我会逐条核实你的每一条发现（属实 / 部分属实 / 不属实），所以每条都要有能对照的代码证据和具体触发场景。宁可少而准，不要凑数；纯代码风格、命名偏好和“可以更优雅”之类的意见不要写。SwiftUI 的写法已经在 2026-11 审计过一次，见背景文档，除非是正确性问题，否则不必重复。

## 我已核实的事实（可直接引用，不必重新证明）

1. `jgv-selftest` 每次运行都会在用户真实的 `~/Library/Preferences` 留下空的偏好文件。现有 189 个 `JiGuangVisionMac.SelfTest.<UUID>.plist`，来自 `Sources/jgv-selftest/SettingsAndMediaSelfTests.swift:45`；另有 138 个 `jgv-selftest-calibration-<UUID>.plist`，来自 `Sources/jgv-selftest/VideoEstimateSelfTests.swift:68`。两处都调用了 `removePersistentDomain(forName:)`，但 cfprefsd 仍会留下 42 字节的 plist。
2. 用户真实的偏好域 `com.jiguang.visionmac` 里有 `NSWindow Frame main` 和 `NSWindow Frame GoToSheet`。
3. `scripts/ui-smoke-test.sh` 和若干 `scripts/*.swift` 界面脚本会调用 `activate()`，并发送 `CGEvent` 按键（例如 `ui-smoke-test.sh:457-470`、`:1124`、`:1139`）。
4. 应用的“下载 VOSR 模型”入口打开 `https://github.com/JiGuangYa/jiguang-vision-mac/releases/latest`（`Sources/JiGuangVisionMac/AppModel.swift:354`）。VOSR 模型包只挂在 GitHub `v1.5.0` Release 上。

## 审查范围与优先级

按下面顺序投入精力。每个方向都要看代码，不要只看文档。

1. **用户可感知的正确性缺陷**：数据丢失、覆盖已有文件、输出错误或静默降级、恢复/续跑出错、崩溃、卡死、子进程残留、临时文件残留、磁盘写满。范围是图片、视频、补帧、生成式、显示器适配、壁纸、批量调度、异常恢复和模型安装的全部链路。
2. **复核上一轮“已确认但未修复”的项**：`docs/reviews/2026-11-12-core-concurrency-review.md` 里的 B5、RC4、I2–I7、V3、S5、S6 和“理论项”。逐条判断它在当前代码中是否仍存在、触发条件有多现实、值不值得这一轮修。上一轮修复引入的新问题也要找，相关提交是 #51、#53，即 `41d233e..225c098`。
3. **测试隔离**：找出所有会读写用户真实数据或真实偏好域的测试和脚本，包括 `jgv-selftest`、`scripts/*.sh`、`scripts/*.swift`、`verify-app-runtime.sh`、`ci-media-smoke.sh`、`regression-test.sh`。重点是以下几种：
   - `UserDefaults(suiteName:)`；
   - `UserDefaults.standard`；
   - `defaults write`；
   - 用 `CFFIXED_USER_HOME`/`HOME` 隔离的测试副本是否真的不写真实偏好域，以及 AppKit 窗口位置自动保存；
   - 写 `~/Library/Application Support`、`~/Library/Caches`、通知中心；
   - 测试结束后的遗留物。

   对上面第 1、2 条事实，给出根因和不留文件的修复方向。
4. **后台可运行的界面验证**：列出哪些界面测试会抢前台，并评估能否改为不抢焦点的方式。可选方式有无界面诊断、`open -g -n` 加隔离环境后只读 AX 或截图、`AXUIElementPerformAction` 而不 `activate`。哪些检查确实无法后台化，也写明。这一条只做评估和建议。
5. **自动更新与发布链路**：
   - 更新清单、签名校验、下载续传、暂存、退出时安装、重启：降级、TOCTOU、半成品、权限、回滚。涉及 `UpdateManifest.swift`、`UpdateInstaller.swift`、`UpdateDownloadPolicy.swift`、`UpdateController.swift`。
   - `release-version.sh`、`build-app.sh`、`verify-release-artifacts.sh`、`validate-project.sh`、`publish-update.sh`：失败模式，以及能否先发到测试源 `vision-e2e`（`UPDATE_REMOTE_DIR` / `UPDATE_FEED_URL`）。还要看旧 `update.json` 能否回滚，以及上面第 4 条在新建 Latest Release 时会不会断。
6. **资源与性能**：内存峰值、临时空间预算、长批次的句柄或进程泄漏、主线程阻塞。只报有具体场景的问题。
7. **文档与代码不一致**：`PRODUCT_STATUS.md`、`README.md` 中与代码实际行为不符的说法，例如数值、上限、支持范围。
8. **Windows 规划的规格引用**：核对 `docs/windows-v1/PLAN.md` 第 6 节表格里引用的 Mac 行为、数值和函数名与当前代码是否一致。只列不一致之处。

## 不要做的事

- 不修改任何文件，不写补丁。
- 不运行构建、测试、应用或任何脚本。
- 不访问网络、更新服务器或 GitHub。
- 不读用户的 `~/Library` 数据、样片或其他会话的 worktree。
- 不报没有代码证据的猜测；确实拿不准的写进“待验证疑点”，并说明我该怎么验证。

## 报告格式（用中文）

1. **结论**：三到五句话，概括项目当前最值得修的问题。
2. **发现清单**：按严重程度排序，高、中、低。每条包含：
   - 编号（例如 `R1-01`）、严重程度、类别；
   - 位置：`文件:行号`，可以多处；
   - 触发场景：具体到操作步骤或输入；
   - 用户可见的影响；
   - 证据：关键代码的逻辑说明，可以引几行代码；
   - 根因；
   - 建议修复方向，以及修复后旧数据、旧设置、旧输出是否保持不变；
   - 回归诊断：怎样写一个修复前会失败、修复后通过的 `jgv-selftest` 检查或脚本用例；
   - 置信度：高、中、低。
3. **上一轮未修复项复核**：逐条给出“仍存在 / 已不存在 / 情况变化”，并说明这一轮修不修及理由。
4. **测试隔离与前台问题**：清单，并附修复建议。
5. **待验证疑点**：拿不准的问题，以及验证方法。
6. **建议批次划分**：把建议修复的项分成互不改同一批文件的批次，标出每批涉及的文件、批次间的依赖，以及哪些批次带 GPU 或耗时测试、不能和别的批次并行。
7. **实际运行的命令**：列出你运行过的只读命令。
8. **未覆盖范围与剩余风险**。
