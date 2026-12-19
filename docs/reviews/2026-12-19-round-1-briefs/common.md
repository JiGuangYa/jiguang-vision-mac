# 公共说明（JiGuang Vision 第 1 轮）

## 项目背景

JiGuang Vision 是面向 Apple Silicon 的原生 macOS 本地 AI 影像增强应用：图片超分、视频超分、RIFE 补帧、先超分再补帧，另有实验性 VOSR 生成式重绘（Core ML）。Swift 6 语言模式，SwiftPM 工程（`Package.swift`），部署目标 macOS 13。推理调用打包在 `vendor/tools` 的 realesrgan-ncnn-vulkan / rife-ncnn-vulkan，以及 FFmpeg，都以子进程方式运行。

模块：
- `Sources/JiGuangVisionCore`：流水线、预检、分段、验收、原子提交、异常恢复、模型安装、自动更新（不依赖界面）。
- `Sources/JiGuangVisionMac`：SwiftUI / AppKit 界面与 `AppModel`。
- `Sources/jgv-cli`：命令行。
- `Sources/jgv-selftest`：不依赖 XCTest 的自检程序，当前约 700 项。
- `scripts/`：构建、打包、签名、发布、回归和界面测试脚本。

当前已发布版本是 v1.6.2 / build 152，2026-11-13 通过自托管更新源 `https://apps.jiguang.fun/updates/vision/update.json` 发布。安装包为 ad-hoc 签名、未经公证。项目不使用 CI，本机验证是唯一的合并门禁。

## 分支与工作目录

- 当前开发分支：`claude/windows-v1-plan`，即 `main`（071dcae）加一份 Windows 第一版规划文档。
- 你的工作目录是本说明调用时 `-C` 指定的 worktree。`vendor/tools` 和 `vendor/models` 是指向主检出的符号链接，**只读**。
- 主检出 `<repo>` 只可读，不要修改，也不要在那里运行任何命令。

## 背景文档

- `README.md`：安装、自动更新、发布、开发与测试命令。
- `PRODUCT_STATUS.md`：当前能力与支持边界，**作为行为规格**。
- `CHANGELOG.md`：版本历史；`[Unreleased]` 段为当前开发版本。
- `BENCHMARKS.md`、`MODEL_EVALUATION.md`：性能与模型取舍。
- `docs/reviews/2026-11-12-core-concurrency-review.md`：上一轮核心并发与恢复评审，含已修复项和“已确认但未修复”的清单。
- `docs/windows-v1/PLAN.md`：Windows 第一版规划，第 6 节把 Mac 版行为当作规格引用。
- 主检出里未入库的 `<repo>/docs/swiftui-audit/README.md`：上一轮 SwiftUI 审计的剩余待办（只读）。

## 硬性约束（每一批都适用）

1. **不在前台操作界面**：不激活任何应用，不发送合成键盘或鼠标事件（`CGEvent` 等），不用 `osascript` / AppleScript 控制界面，不抢用户焦点。`scripts/ui-smoke-test.sh` 以及 `scripts/*-test.swift`、`capture-workspace.swift` 这类会 `activate()` 或发 `CGEvent` 的脚本**一律不运行**。界面验证只用无界面诊断，或 `open -g -n` 加隔离环境在后台启动后截图。
2. 所有构建和测试命令都加 `nice -n 10`。
3. 测试的数据路径和偏好域全部隔离，绝不读写用户真实的资料库、设置、恢复记录、模型目录和导出目录。这些包括 `~/Library/Application Support/JiGuang Vision Mac`、`~/Library/Caches/com.jiguang.visionmac`，以及偏好域 `com.jiguang.visionmac`。
   - AppKit 会把窗口位置写进应用真实的偏好域。后台启动测试副本前先 `defaults export com.jiguang.visionmac <备份>`，结束后 `defaults import` 还原。
   - 测试跑完不能在 `~/Library/Preferences` 留下偏好文件。
4. 用户的私人样片只读，只做数值断言；不查看、不描述内容，不复制进仓库。
5. 不碰其他会话的 worktree，例如 `<repo>/.claude/worktrees/` 下的目录。
6. 不提交、不推送、不合并、不打标签、不发布。不运行 `build-app.sh`、`sign-and-notarize.sh`、`publish-update.sh`、`package-*.sh` 这类打包、签名、公证或发布脚本，不改版本号和 build 号，不连接更新服务器。
7. 有疑问时以项目自己的 README、PRODUCT_STATUS.md 和 docs 为准。
