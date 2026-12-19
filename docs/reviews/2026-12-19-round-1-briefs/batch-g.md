
# 本批：G 文档与规格同步

本批**只改文档**，不改任何代码、脚本或测试。上面“实施批次通用要求”里有两条本批例外：
- “`README.md`、`PRODUCT_STATUS.md` 不要改”不适用，本批就是改这两份文档；
- “修复前失败”的要求不适用。

分支：`codex/r1-g-docs`，从集成提交 `6225744` 切出。A–F 六批修复，以及发布前复审后的 H1–H3 三批，都已合并，用 `git log --first-parent 78df611..HEAD` 查看。上面公共说明里“当前开发分支”一节已过时，以这里为准。

## 允许修改的文件

- `README.md`
- `PRODUCT_STATUS.md`
- `docs/windows-v1/PLAN.md`

`CHANGELOG.md` 本批不追加条目。

## 现状（已核实）

只读审查报告 `docs/reviews/2026-12-19-round-1-codex-audit.md` 有两节列出了文档与代码的不一致，请逐条处理：
- “文档需要同步修正的地方”，约第 966 行起；
- “Windows 规划第 6 节”，约第 977 行起。

报告基于 `78df611`，本轮已经修掉其中几处，**以当前 HEAD 的代码为准**：
- 单张图片的推理前磁盘检查：B 批已补上，`preflightFaithfulImageSpace`，见 `Sources/JiGuangVisionCore/FaithfulImageScheduling.swift`。
- 多脚本 `bash -n`：E 批已把 `validate-project.sh` 改成逐个文件检查，并新增 `scripts/publish-update-test.sh`。README 里给出的 `bash -n A B C` 命令仍然只检查第一个文件，需要改。
- 分段空间 `--chunk-gb`：C 批之后 CLI 严格接受 1–64，与 Core 一致；GUI 仍是 2–16。CLI 帮助文字已更新。
- 音轨验收：C 批之后按复用后的时间线验收，期望时长为 `min(输入音轨时长, max(0, cutoff - start))`。其中 `cutoff = 视频偏移 + 视频时长`，`start` 是该音轨相对容器起点的位置。见 `Sources/JiGuangVisionCore/MediaProcessor+VideoAudit.swift` 的 `audioTimelineIssue`。
- 工具发现：A 批之后 `ToolLocator.discover` 只读，旧版 VOSR 模型迁移只在正式应用取得实例锁后进行。设置 `JGV_ISOLATED_TOOL_DISCOVERY=1` 或 `JGV_UI_SMOKE_TEST_ROOT` 时，跳过用户 Application Support、`dist/` 和当前目录。
- 发布启动检查：`verify-app-runtime.sh` 用 `--jgv-release-launch-probe` 在进入 SwiftUI 前打印 `JGV_RELEASE_LAUNCH_PROBE_OK` 并退出，见 `Sources/JiGuangVisionMac/JiGuangVisionMacApp.swift`。
- 发布脚本：`publish-update.sh` 的规则如下：
  - 测试源的 `UPDATE_REMOTE_DIR` 和 `UPDATE_FEED_URL` 必须一起设置，最后一级目录名一致；
  - `v<版本>` 标签必须指向 HEAD，已跟踪文件必须干净；
  - HTTP 200 时把旧 `update.json` 备份到 `dist/update-backups/update-<build>-<UTC>.json`。
- 模型安装：F 批之后，只在安装成功或确认已安装后修剪旧备份，并保护安装源及其符号链接所在的备份。应用内安装跟随选中的符号链接。
- VOSR 模型包：应用里的下载链接打开 `https://github.com/JiGuangYa/jiguang-vision-mac/releases/latest`（在 `Sources/JiGuangVisionMac/AppModel.swift` 里搜索 `releases/latest`）。GitHub 上的 v1.6.2 Release（2026-12-05）已经附上 `JiGuang-VOSR-CoreML.zip`，与 1.1.0、1.5.0 是同一份，SHA-256 为 `de31ac9d…cdcd`。以后每个新的 Latest Release 也都会附上同一个模型包。文档中“模型包仍从 GitHub v1.5.0 Release 下载”这类说法已过时，应改为：从最新 Release 下载；模型包跨版本通用，不要求与应用同版本。
- H1–H3（复审跟进）之后的变化：
  - `publish-update.sh`：正式目录 `/var/www/updates/vision` 和正式 feed `https://apps.jiguang.fun/updates/vision/update.json` 只能成对使用；两项都是非正式值时，仍要求末级目录名一致。
  - 模型备份修剪还会保护正式目录本身、它的解析目标和替换后归档的旧链接。
  - 音轨验收：音轨时长来自容器或视频兜底时，符合 C 批公式或旧公式 `min(输入时长, 视频时长)` 任一即可。
  - 照片保真的图片也做单张空间预检。
  - GUI 视频估时遇到异常数值时不显示估时。
  - `regression-test.sh`、`ci-media-smoke.sh`、`build-app.sh` 和 `verify-release-artifacts.sh` 启动的 `jgv-cli` 都在工具发现隔离下运行；`regression-test.sh` 用 `JGV_RESOURCES_DIR` 指向 `dist/` 里应用包的资源。README 的开发与测试一节如果描述了这些脚本会读什么，请同步。
- R1-10 的结论是“记（文档说明）”：最后一段是开放尾段，8 帧保底可能超过用户设定的分段上限。请在 PRODUCT_STATUS 和 README 的分段说明里写清楚。

本轮的用户可见变化见 `CHANGELOG.md` 的 `[Unreleased]` 段，共 28 条。README 和 PRODUCT_STATUS 里描述到的相关行为（自动更新、仅重试失败项、恢复卡片、发布流程、开发与测试命令）请同步。

## 目标

README、PRODUCT_STATUS 和 Windows 规划第 6 节与 HEAD 的代码一致：
- 不夸大，例如“一次内核调用”“异常退出不留正式文件”这类说法，按审查报告和代码改准确；
- 不遗漏必要的边界，例如开放尾段、容差、例外情况。

Windows 规划第 6 节把 Mac 版行为当作规格引用，请按报告逐条修正：数值、条件和顺序都对照代码核实；引用的文件和行号以 HEAD 为准，函数名优先于行号。

不改变文档的整体结构和语气，只修改不准确或缺失的句子。不新增与本轮无关的内容。

## 验收

- 报告里给出一张表，每处修改一行，三列分别是：文档位置（`文件:行号`）、原说法摘要、新说法摘要和代码依据（`文件:行号` 或函数名）。
- 审查报告两节里的每一条，都标明处理方式：已改，说明改在哪里；本轮代码已修复后改写，说明怎么改写；不改，说明原因。
- `nice -n 10 ./scripts/validate-project.sh` 通过。它会核对部分文档内容。
- `git diff --stat` 只涉及上面三个文件。

## 不要做的事

- 不改代码、脚本、测试、`CHANGELOG.md` 和 `docs/reviews/`。
- 不改版本号，不在 README 或 PRODUCT_STATUS 里写“v1.6.3”这类新版本号。版本号由我在发布分支统一更新。
- 不运行构建以外的测试脚本，`validate-project.sh` 除外。
- 不描述用户私人样片，不新增截图。
