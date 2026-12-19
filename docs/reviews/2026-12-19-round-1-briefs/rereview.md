
# 本次任务：第 1 轮集成改动的只读复审

本次是**只读**复审，工作目录处于 `claude/round-1` 的集成提交（detached HEAD）。不修改任何文件，不运行构建、测试或任何会写文件的命令。可以使用 `git log`、`git diff`、`git show`、`rg`、`sed -n`、`cat` 这类只读命令。

上面公共说明里“当前开发分支”一节已过时，以这里为准：
- 基线 `78df611`：v1.6.2（071dcae）加 Windows v1 规划文档。
- 集成分支 `claude/round-1` 合并了 A–F 六批修复，每批一个提交加一个合并提交。用 `git log --first-parent 78df611..HEAD` 查看。
- 审查范围是 `git diff 78df611..HEAD`，约 25 个文件：Swift 源码、自检、`scripts/` 下的 Shell 脚本和 `CHANGELOG.md`。
- 本轮的核实结论和批次说明见 `docs/reviews/2026-12-19-round-1-review.md`，原始审查报告见 `docs/reviews/2026-12-19-round-1-codex-audit.md`。

各批内容：
- A：测试偏好域隔离（`SettingsBackend`），`ToolLocator.discover` 改为只读（迁移移到实例租约之后），`--jgv-release-launch-probe` 无界面启动探针与 `verify-app-runtime.sh`。
- B：每张忠实超分图片都做空间预检；回退逐张推理时目录重建失败只标记单张失败。
- C：视频音轨按复用后的时间线验收；`probe` 拒绝非有限或溢出的数值；CLI 数字参数严格解析；图片命令拒绝 `--strip-metadata`。
- D：`QueueStatePlanning.swift` 抽出队列、停放队列、失败重试和恢复卡片逻辑；`AppModel` 改用它们。
- E：更新安装前重读目标应用的 Info.plist 并比较 build；安装失败且暂存包已消失时清空 `readyUpdate`；`publish-update.sh` 的测试源门禁、标签与工作树检查、旧清单备份；`validate-project.sh` 逐个文件做 `bash -n`；离线发布桩测试。
- F：VOSR 模型备份只在安装确认成功后修剪，并保护安装源、符号链接和中间链接所在的备份；回滚提示文案；安装器自检使用独占目录。

## 请重点检查

1. **回归**：新代码是否破坏了原有行为，尤其是 PRODUCT_STATUS.md 里写明的行为。包括：
   - 自动更新的正常路径（下载、校验、暂存、退出时安装、重新启动安装、管理员路径）；
   - 模型安装、回滚和备份修剪；
   - 队列切换、暂停与继续、仅重试失败项、异常恢复；
   - 视频验收和 CLI 的合法输入。
2. **合并交互**：各批分别从不同的提交切出（A 之后的 B、C、E，以及 B+D 之后的 F），合并后的组合是否有冲突或遗漏。例如 `AppModel` 里的状态、`jgv-selftest/main.swift` 的注册、`CHANGELOG.md` 的条目、`validate-project.sh` 的步骤。
3. **发布风险**：`publish-update.sh`、`verify-app-runtime.sh`、`validate-project.sh` 和 `build-app.sh` 的组合能否按 README 的发布流程跑通。特别是：
   - 测试源 `vision-e2e` 需要同时设置 `UPDATE_REMOTE_DIR=/var/www/updates/vision-e2e` 和 `UPDATE_FEED_URL=https://apps.jiguang.fun/updates/vision-e2e/update.json`；
   - 标签必须指向 HEAD、已跟踪文件必须干净；
   - 启动探针在 ad-hoc 签名的 release 包上能否稳定通过。
4. **测试隔离**：自检、`ci-media-smoke.sh`、`regression-test.sh` 和 `validate-project.sh` 是否还会读写用户真实的 Application Support、偏好域、`~/Library/Preferences` 或 `$TMPDIR` 根目录。
5. **新代码本身的正确性**：边界条件、错误路径、并发与取消、文件系统竞态。

不要重复报告第 1 轮审查文档里已经核实并记为“记”或“不修”的项目，除非本轮的改动让它变得更严重。

## 报告格式

用中文写。每个问题一条，按严重程度从高到低排列，每条包括：
- 编号（R2-01 起）、定级（高 / 中 / 低）；
- 位置：`文件:行号`，以 HEAD 为准；
- 问题：一两句说清楚；
- 触发场景：具体输入、状态或操作序列；
- 证据：引用相关代码，并说明你如何确认（读了哪些调用方、数据流怎样走）；
- 是否由本轮引入：是 / 否 / 加重。

最后单列：
- “检查过、确认没有问题”的重点，每项一句；
- 你没能检查到的范围。

没有发现问题也要照实说，不要为了凑数报告推测性的问题；不确定的标为“待核实”并说明缺什么证据。
