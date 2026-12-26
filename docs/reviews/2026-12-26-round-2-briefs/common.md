# 公共说明（JiGuang Vision 第 2 轮 · 向同类开源软件学习）

## 项目

JiGuang Vision 是 Apple Silicon 上的原生 macOS 本地 AI 影像增强应用：图片超分、视频超分、RIFE 补帧、先超分再补帧，另有实验性 VOSR 重绘。Swift 6 语言模式，SwiftPM，部署目标 macOS 13。推理和编解码以子进程方式调用 realesrgan-ncnn-vulkan、rife-ncnn-vulkan、FFmpeg。

- `Sources/JiGuangVisionCore`：流水线、预检、分段、验收、原子提交、异常恢复。
- `Sources/JiGuangVisionMac`：SwiftUI / AppKit 界面与 `AppModel`。
- `Sources/jgv-cli`：命令行。
- `Sources/jgv-selftest`：不依赖 XCTest 的自检，约 877 项。
- 行为规格看 `PRODUCT_STATUS.md` 和 `README.md`；历史看 `CHANGELOG.md`。

当前发布版 v1.6.3 / build 178。本机验证是唯一的合并门禁，没有 CI。

## 本轮分工

本轮有 5 个批次，各在自己的 worktree 里并行：
- A 视频素材兼容（旋转、像素比例、可变帧率、隔行、HDR/10-bit）
- B 字幕与 MKV 容器（A 合并后才开始）
- C 补帧（系统补帧引擎、目标帧率、慢动作）
- D 图片尺寸与输出（自定义尺寸、命名模板、保留子文件夹、文件日期）
- E 预设与入口（预设、粘贴、拖出、Finder 服务）

几批都会碰 `Models.swift` 的 `ProcessingOptions`、`WorkspaceInspector.swift`、`jgv-cli/main.swift` 和 `MediaProcessor+Video.swift`。为了好合并：
- **新逻辑放进新文件**，在共享文件里只留尽量小的接入点，不重排、不改格式、不顺手重构。
- `ProcessingOptions` 每个功能只加一个字段（多个相关设置放进一个新的 Codable 结构体），解码用 `decodeIfPresent` 加默认值。**旧设置和旧恢复记录解码后，输出必须与现在完全一致**，除非本批“目标”里明确写了要改默认行为。
- 只做本批的事。发现别的问题写进报告。

## 硬性约束

1. **不在前台操作界面**：不激活任何应用，不发合成键鼠事件，不用 `osascript` 控制界面，不抢焦点，不读写系统通用剪贴板（测试用 `NSPasteboard(name:)` 建独立剪贴板）。`scripts/ui-smoke-test.sh`、`scripts/*-test.swift`、`capture-workspace.swift` 一律不运行。
2. 所有构建和测试命令加 `nice -n 10`，构建加 `-j 3`（这台机器是 M4 / 16 GB，同时跑着好几批和用户自己的工作）。
3. 会用到 GPU 的命令（realesrgan、rife、VideoToolbox、`jgv-cli` 处理媒体）和计时测试，都用同一把锁串行：`/usr/bin/lockf -k /tmp/jgv-gpu.lock <命令>`。
4. 测试数据和偏好域全部隔离，绝不读写用户真实的设置、恢复记录、模型目录和导出目录：`~/Library/Application Support/JiGuang Vision Mac`、`~/Library/Caches/com.jiguang.visionmac`、偏好域 `com.jiguang.visionmac`。跑 `jgv-cli` 时设 `JGV_ISOLATED_TOOL_DISCOVERY=1`。测试结束不能在 `~/Library/Preferences` 留文件。
5. 只在本 worktree 内改文件。主检出 `/Users/jiguang/Projects/jiguang-vision-mac` 和其他 worktree 只读。
6. **不提交、不推送、不合并、不打标签、不发布**，不运行 `build-app.sh`、签名、公证、打包、发布脚本，不改版本号，不连更新服务器。完成后把改动留在工作区，由我审查后提交。
7. 不新增第三方依赖，不下载模型或二进制。可以学习同类软件的做法和公开文档，**不要复制 GPL / AGPL / 非商用许可项目的源码**。
8. 测试素材用 FFmpeg `lavfi` 合成，分辨率小、时长短，单个检查脚本尽量在一分钟内跑完；互不依赖的非 GPU 检查可以并行。

## 开始前

```bash
ln -s /Users/jiguang/Projects/jiguang-vision-mac/vendor/tools vendor/tools
ln -s /Users/jiguang/Projects/jiguang-vision-mac/vendor/models vendor/models
```

这两个链接被 `.gitignore` 忽略，内容只读。FFmpeg 用 `/opt/homebrew/bin/ffmpeg`（7.1.1）。应用打包的 FFmpeg 同源，已确认含 `zscale`、`tonemap`、`bwdif`、`idet`、`fps`、`setsar`、`atempo`、`mpdecimate`，以及 `mov_text`、`ass`、`srt`、`prores_videotoolbox` 编码器。

## 构建与测试

```bash
nice -n 10 swift build -j 3 --disable-sandbox -c debug -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
nice -n 10 .build/debug/jgv-selftest
nice -n 10 swift build -j 3 --disable-sandbox -c release -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
nice -n 10 .build/release/jgv-selftest
nice -n 10 ./scripts/validate-project.sh
```

- 新增行为都要有自检，写进新的 `Sources/jgv-selftest/<主题>SelfTests.swift`，在 `main.swift` 里只登记一两行。
- 修 bug 的检查必须**修复前失败、修复后通过**，两次输出都摘进报告。
- 除了纯函数自检，还要用 `.build/release/jgv-cli` 对合成素材跑真实端到端验证，用 ffprobe 和逐帧数值核对成品。
- 偶发失败单独重跑三次并记录，不放宽阈值，不无证据归咎别的批次。

## 界面

- 界面文字用中文，短，说清后果；沿用现有 Form / Section / Picker 写法、`accessibilityIdentifier` 命名（`settings.xxx`）和 `VisionDesignSystem`。
- 新控件要有 VoiceOver 标签，能用键盘操作。
- 处理中、任务锁定时要和现有设置一样禁用。
- 任何会改变画面或丢掉内容的处理都要让用户看得见，不能悄悄降级。

## 报告

`README.md`、`PRODUCT_STATUS.md`、`CHANGELOG.md` 都**不要改**，文案写进报告，由我统一合入。最后的报告用中文，写到 worktree 根目录的 `CODEX_REPORT.md`（不要提交），并在完成消息里给出结论摘要。内容：

1. 结论；
2. 改动清单（`文件:行号`）和设计取舍；
3. 实际运行的命令和输出摘录，含修复前失败与修复后通过的对照、自检通过数；
4. 端到端实测数据；
5. 旧数据、旧设置、旧恢复记录、旧输出的兼容性；
6. 给用户看的 CHANGELOG 条目（中文，先写用户遇到的现象，再写现在的行为，最后写是否影响旧数据），以及 README / PRODUCT_STATUS 需要改的句子；
7. 剩余风险、没做的事、需要用户在界面上手工核对的项目。
