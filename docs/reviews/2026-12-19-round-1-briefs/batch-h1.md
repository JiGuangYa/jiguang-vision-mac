
# 本批：H1 模型备份保护与发布源门禁（复审跟进）

分支 `codex/r1-h1-install-publish`，从集成提交 `dcbe479` 切出。A–F 六批已合并，用 `git log --first-parent 78df611..HEAD` 查看。上面公共说明里“当前开发分支”一节已过时，以这里为准。

本批处理发布前复审的三项发现，原文在 `<scratchpad>/round1/rereview-report.md`，只读。

## 允许修改的文件

- `Sources/JiGuangVisionCore/GenerativeModelInstaller.swift`
- `scripts/install-generative-models.sh`
- `Sources/jgv-selftest/ArchiveHardeningSelfTests.swift`
- `Sources/jgv-selftest/GenerativeModelInstallerSelfTests.swift`
- `scripts/publish-update.sh`
- `scripts/publish-update-test.sh`
- `CHANGELOG.md`

## 现状（已核实）

**R2-01：清理备份时没有保护正式目录本身依赖的备份。**
- `performInstall` 的保护集合 `protectedSources` 只有 `source`、`resolvedSource`、`bundleRoot` 及其解析路径，没有 `destination`，见 `GenerativeModelInstaller.swift:564` 一带。
- 如果正式目录 `vosr-coreml` 是指向某份旧备份 B1 的符号链接，`validateBundle(destination)` 会跟随链接校验通过（`DurableFileSystem.walkTree` 使用 `FTS_COMFOLLOW`）。随后 `pruneSupersededBackups(... keeping: nil ...)` 保留更新的 B2，删掉 B1，函数仍返回“已安装”。成功替换后的修剪路径同理。
- Shell 版 `install-generative-models.sh` 的 `prune_backups` 用 `pending=("$selected" "$resolved" "$bundle_root")`，也没有 `$target`。
- 这需要用户手动把正式目录做成链接，应用本身不会这样做；但一旦发生，后果是报告成功、模型却已不可用。

**R2-08：Shell 安装器过早把模型入口解析成物理路径。**
- 第 438 行 `bundle_root="$(cd -P -- "$candidate" && pwd -P)"` 丢掉了原始的 `$candidate`。
- 如果用户选的外层目录里，模型入口是一条经过某份旧备份内中间链接的链路，那份备份不在保护集合里，可能被删。
- Swift 版同时保留了 `bundleRoot` 和它的解析路径，没有这个问题。

**R2-05：发布源门禁只比较最后一级目录名。**
- `publish-update.sh:21–30` 要求 `UPDATE_REMOTE_DIR` 和 `UPDATE_FEED_URL` 同时设置，并比较 `${remote_dir##*/}` 和 feed 目录的最后一级名。
- 例如 `UPDATE_REMOTE_DIR=/var/www/updates/vision` 配 `UPDATE_FEED_URL=https://apps.jiguang.fun/updates/test/vision/update.json`，两者末级都是 `vision`，能通过门禁。这时会从测试地址读清单（404 视为首次发布、跳过备份），再写进正式目录。
- 正式源是 `remote_dir=/var/www/updates/vision` 配 `feed_url=https://apps.jiguang.fun/updates/vision/update.json`，即脚本里的默认值。

## 目标

- **备份保护**：Swift 和 Shell 两版安装器修剪备份时，同时保护正式目录本身、它的解析目标，以及从正式目录出发的中间链接所在的备份。Shell 版还要保护原始 `$candidate` 链路上的备份。
  - 无法解析时沿用 F 批的规则：本次跳过修剪。
  - 正常安装（正式目录是普通目录）的修剪结果不变：保留刚生成的备份或最新一份，其余照旧清理。
- **发布门禁**：正式目录和正式 feed 只能成对使用。
  - `remote_dir` 等于正式目录，或 `feed_url` 等于正式 feed 时，另一项也必须是正式值，否则在读取签名密钥和联网之前失败；
  - 两项都是非正式值时，保留现有的末级目录名一致检查。
  - 不设置两个变量时仍然发布正式源，行为不变。

## 验收

先写检查，在未修复的代码上运行确认失败，再修复。至少覆盖：
1. Swift：正式目录是指向旧备份 B1 的链接，另有更新的 B2，从第三个位置的有效模型安装，模型确认已安装。期望 B1 保留，正式链接仍然有效。
2. Swift：同样布局，但正式目录内容无效、需要替换。期望安装成功后，修剪不删除新正式目录依赖的任何东西。如果这一场景下交换操作会替换链接本身，请如实说明实际行为，并按代码事实写检查。
3. Shell：正式目录是链接时的保护；外层目录里的模型入口经过另一份备份内中间链接时的保护。用临时 HOME 运行。
4. 离线发布测试新增：
   - 正式目录配一个非正式 feed（末级同名 `vision`）；
   - 正式 feed 配一个非正式目录（例如 `/var/www/updates/test/vision`）。

   两例都要在签名之前失败，且不调用任何网络或签名桩。原有 12 例保持通过。

报告修复前和修复后的输出摘录、严格构建、两种自检的通过数、`validate-project.sh` 结果，以及偏好目录前后对比。

## 不要做的事

- 不改模型清单、哈希、解压参数、安装锁协议和原子交换机制。
- 不读写真实的 `~/Library/Application Support/JiGuang Vision Mac/models`。
- 不连接更新服务器，不读钥匙串，不运行真正的发布。

## CHANGELOG

在 `[Unreleased]` 段追加条目。按公共要求写法：先写现象，再写现在的行为，最后写旧数据是否受影响。纯测试改动合并进一条“开发与测试”说明。
