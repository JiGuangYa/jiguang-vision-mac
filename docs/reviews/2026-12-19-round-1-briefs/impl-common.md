
# 实施批次通用要求

## 背景

本轮修复以只读审查报告为依据。报告的仓库内副本是 `docs/reviews/2026-12-19-round-1-codex-audit.md`。我对每条发现的核实结论见 `docs/reviews/2026-12-19-round-1-review.md`。本批“现状”一节列出的事实是我已经核实过的，可以直接采用；其他说法仍需你自己对照代码确认。

## 工作方式

- 你在独立 worktree 里工作，分支已由我建好。沙箱是 `danger-full-access`，但**只在本 worktree 内修改文件**。
- **不提交、不推送、不合并、不打标签、不发布**。完成后保持修改未提交，由我审查后提交。
- 只修改本批“允许修改的文件”里列出的文件。
  - 确实需要改别的文件时，先停下，在报告里说明原因，不要自行扩大范围。
  - 新增的测试文件在 `Sources/jgv-selftest/main.swift` 里登记时，只加必要的一两行。
- `README.md`、`PRODUCT_STATUS.md` 不要改，文档由我统一更新。
- `CHANGELOG.md`：只在 `## [Unreleased]` 段内追加中文条目。
  - 每条先写用户遇到的现象，再写现在的行为，最后写旧数据、旧设置或旧输出是否受影响。
  - 用户感受不到的纯测试改动，合并成一条“开发与测试”说明。

## 构建与测试命令

所有命令都要加 `nice -n 10`。

```bash
nice -n 10 swift build --disable-sandbox -c debug -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
nice -n 10 swift build --disable-sandbox -c release -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete -Xswiftc -warn-concurrency
nice -n 10 .build/debug/jgv-selftest
nice -n 10 .build/release/jgv-selftest
nice -n 10 ./scripts/validate-project.sh
```

- `validate-project.sh` 只做 typecheck 和无界面测试，可以运行。
- **不运行**以下脚本：
  - `scripts/regression-test.sh`、`scripts/regression-generative.sh`、`scripts/system-stress-test.sh`（GPU 和长时间测试，由我在合并后串行运行）；
  - `scripts/ui-smoke-test.sh` 及 `scripts/*-test.swift` 界面驱动；
  - `scripts/build-app.sh`、打包、签名和发布脚本。
- 新增的回归检查必须**在修复前失败、修复后通过**。
  - 先写检查，在未修复的代码上运行，确认失败，保留输出摘录；然后再修复。
  - 本批如有例外，会单独说明。

## 报告

最后一条消息写中文报告，包含：

1. 结论；
2. 根因；
3. 改动清单（`文件:行号`）；
4. 设计取舍；
5. 实际运行的命令和输出摘录：修复前失败、修复后通过的回归检查各一段；严格构建、自检的通过数；
6. 旧数据、旧设置、旧输出的兼容性说明；
7. 剩余风险和没做的事。

## 并行运行

本批和另外两批同时运行，各自在自己的 worktree 里构建和自检。

如果有与计时或并发相关的检查偶发失败：
- 单独重跑它三次，在报告里记下每次的结果；
- 不要放宽阈值；
- 没有证据时，不要把失败归咎于其他批次。
