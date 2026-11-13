# 核心并发与恢复正确性评审（2026-11-12）

范围：`Sources/JiGuangVisionCore` 及 `Sources/JiGuangVisionMac` 中驱动它的部分，基线 `f4a421c`（v1.6.1 / build 130），以 `PRODUCT_STATUS.md` 为规格。分支 `claude/vision-core-review-4c934b`，只在本地提交，未 push、未开 PR，未改版本号。

方法：五个只读子代理分别审查批量调度、异常恢复、输出安全与子进程、模型安装、视频分段，每条发现都由我本人对照代码复核。能复现的问题先写会失败的 `jgv-selftest` 回归检查，再修复。磁盘格式相关问题用 `hdiutil` 挂载的 exFAT / FAT32 / HFS+ 磁盘映像实测；视频问题用已安装 1.6.x 应用自带的 FFmpeg / RIFE / Real-ESRGAN 端到端实测。

## 验证（2026-11-13 补全）

| 项目 | 结果 |
| --- | --- |
| 严格构建：debug 与 release，`-warnings-as-errors -strict-concurrency=complete -warn-concurrency` | 均通过，0 条警告 |
| `jgv-selftest` | debug 与 release 均 703/703（基线 691，新增 12 项回归），用时约 16 s，与基线相同 |
| 逐提交独立构建 | 在临时分离 worktree 中依次检出 `41d233e`…`1385fd1` 共 12 个提交，每个都用上述严格参数完成 debug 构建并跑 selftest，全部通过（693 → 703）。没有改写本分支历史，临时 worktree 已删除 |
| `scripts/regression-test.sh` | 通过（131 s）。运行前已读脚本：只构建 debug CLI 和 selftest，产物写在 `/tmp`，不签名、不上传、不改版本、不联网。脚本需要 `dist/JiGuang Vision.app`，它被 gitignore，因此临时把主检出里的 v1.6.1 打包产物软链进 worktree，借用其中真实的 Real-ESRGAN、RIFE 和 FFmpeg，被测代码是本分支的 CLI。软链已删除 |
| `scripts/ci-media-smoke.sh` | 通过（71 s）。该脚本测试的是所给应用包内的 `jgv-cli`。为了不运行会签名的 `build-app.sh`，在 scratch 中搭了一个最小应用目录：放入本分支 release 版 `jgv-cli`，FFmpeg/FFprobe 软链到打包产物。V4 让 RIFE 带上 `-v`，旧桩会忽略它，只打印一行百分比标记，于是更新了桩（提交 `48c83e3`），按真实二进制的格式逐帧输出 “… -> … done”，标记改为普通行。补帧阶段因此出现 16 次逐帧进度更新 |
| `scripts/ui-smoke-test.sh` | **未运行**。它需要 `build-app.sh` 打出的应用包，会对临时副本做 ad-hoc `codesign`，要求辅助功能授权（`AXIsProcessTrusted`），并会激活和接管窗口。请在空闲时手动运行：`./scripts/build-app.sh && ./scripts/ui-smoke-test.sh`。RC1 新增的二次确认框不在其覆盖范围内 |

上述验证没有发现本分支引入的失败，所以无需与基线 `f4a421c` 对比定位。

## 已修复

| ID | 严重程度 | 位置（基线行号） | 触发场景 | 提交 |
| --- | --- | --- | --- | --- |
| C1 | **高** | `ProcessingRecovery.swift:1013-1020` `AtomicOutputCommitter.renameExclusively` | exFAT / FAT32（相机 SD 卡、跨平台移动硬盘）及部分网络卷对空闲目标名的 `renameatx_np(RENAME_EXCL)` 返回 `ENOTSUP`，代码只把 `EEXIST` 当作换编号，所以所有图片和视频都在处理完成后提交失败。默认输出在素材旁，直接处理 SD 卡上的素材就一张都交付不了。已安装的 1.6.0 `jgv-cli` 在 exFAT 映像上实测报“Operation not supported”，目录为空。修复：遇到 `ENOTSUP` 时用 `O_CREAT\|O_EXCL` 占名，再把暂存文件 rename 到自己的空占位文件上；rename 失败时只删除仍是自己创建的空占位。两次调用之间崩溃会留下一个空文件，之后不会被覆盖。另加 `jgv-selftest --commit-volume-fixture <目录>` 供手动检查，在 exFAT / FAT32 / HFS+ / APFS 上各跑 40 轮 4 路同名并发提交，全部通过 | `07da3fa` |
| V2 | 中 | `MediaProcessor+Video.swift:877-903` `videoMuxArguments` | 视频轨晚于音轨开始的源（MPEG-TS / AVCHD .MTS、部分 MKV）：FFmpeg 把原片音轨保留在相对容器起点的偏移上，而重建的视频从 0 开始，所以音轨整体晚了这个差值。审计容差是 0.25 s，这个范围内静默通过。实测 1.6.0 CLI 输出闪光在 1.000 s、对应的提示音在 1.221 s。修复：对视频输入加 `-itsoffset (videoStart − containerStart)`（仅限有音轨的源），`-t` 同步延长。修复后两者相差 0.4 ms，180 帧全部保留，延迟音轨的用例保持不变 | `7ba1b96` |
| B1 | 中 | `MediaProcessor+Image.swift:34-47` | 多图目录组的输出目录不可写（锁定的 SD 卡、只读共享、DMG）时，`createDirectory` 抛错跳出任务组，整批暂停；续跑又从该目录开始，后面的目录永远轮不到。单图路径对同样的错误只判该文件失败。修复：目录准备失败时该组逐文件判失败，批次继续；`defer` 清理提前到建子目录之前 | `f64880b` |
| R2 | 中低 | `FaithfulImageScheduling.swift:222-224` | 内存 ≥32 GiB 且 ≥8 CPU 时两路目录组并行。两组的恢复日志追加同时失败（例如系统盘满）时，`for try await` 只抛出第一个错误，第二个 `recoveryCheckpointFailed` 被任务组丢弃，而它携带的是唯一一条“已发布输出”记录。续跑会重新处理该输入并生成 `-2` 重复件；用户恰在此时取消也会造成同样的遮蔽。三个子代理独立发现了这个问题。修复：逐个排空子任务，后续的检查点错误转成 `completedFile` / `workingDirectory` 事件交给 App 合并；第一个错误出现时同时置位兄弟处理器的取消标志，好让它们的 detached CPU 工作也及时停下。新增 package 级并发覆盖初始化器，使双路路径可以在 16 GB 机器上测试 | `72fe0a2` |
| R1 | 中低 | `ProcessingRecovery.swift:393-411` `save` | 工作线程先写恢复日志，之后 UI 才收到进度事件。UI 在这个窗口内写完整快照（处理中退出，或持久化失败后的重试）会删掉日志，已持久化的完成项退回“待处理”，下次保存之前崩溃就会重复处理。修复：`save` 在加锁状态下把同一任务的日志条目并回快照；完成项只在其输入仍待处理时生效，因此不会复活接管时有意丢弃的输出 | `41d233e` |
| RC5 | 中低 | `ProcessingRecovery.swift:570-604` `cleanupWorkDirectories` | (a) 恢复时会去掉已缺失的素材，而“放弃”和接管清理的是这份缩减后的会话，于是该素材的 `.jgv-video-*` 帧目录（常达数 GB）被静默跳过，随后记录清除，目录成为孤儿。(b) 分组图片任务把工作目录建在已解析符号链接的路径下，而白名单父目录未解析，路径中只要有符号链接就会漏清理。修复：清理范围取调用方会话与磁盘记录的并集，父目录同时按原路径和解析后的路径比较；外置卷检查也覆盖同一并集 | `3f716bf` |
| RC1 | 中 | `ProcessingRecovery.swift:642-648`、`AppModel+Recovery.swift:157-177`、`AppModel.swift:262` | 记录里有未挂载的 `/Volumes/<名>`（例如外置输出盘）时，恢复、忽略/放弃都被拒绝，而存在未准备的记录时“开始”按钮一直禁用。磁盘一旦永久不在（损坏、重新格式化、改名），就只能手动删除恢复目录才能再处理任何任务。修复：放弃时如因磁盘缺失被拒，再弹一次确认框，列出缺失的磁盘并说明需要手动清理的 `.jgv-` 目录；只有选“仍然放弃”才清除记录，已挂载卷上的暂存目录照常清理。恢复与接管仍然拒绝。对话框本身没有自动化测试 | `9d82de4` |
| V1 | 中 | `MediaProcessor+Video.swift:953` | 0.25 秒最短分段是旧的按时长分段遗留下来的规则。现在按帧精确分段，它只在预算允许的帧数少于 0.25 秒时才起作用，结果反而越过分段上限和剩余空间检查（该检查只验证 8 帧）。例：1080p60，4× 超分加 4× RIFE，每帧约 363 MB；上限 1 GB 时实际每段 15 帧，约 5.4 GB。修复：删除这条下限 | `83164f7` |
| B3 | 中 | `FaithfulImageScheduling.swift:279-299`、`MediaProcessor+Image.swift:55-161` | 原列为设计风险，2026-11-13 经用户决定修复。目录组不限张数，指定统一输出目录时整批只算一组；推理中间文件要到全组结束才提交，2×/3× 使用 4× 模型时 500 张 12 MP 照片约需 200 GB 临时空间，且没有空间检查，取消或崩溃时整组都没有提交。修复：同一目录（含统一输出目录）按“最多 32 张且不超过 96 MP 推理像素”稳定切组，每组仍只加载一次模型，按输入顺序逐组提交；每组写入前按 4 字节/像素估算它在输出卷上的峰值占用（另加 256 MiB），不足时该组逐文件以“临时空间不足”失败 | `666783b`、`660ddd3`（#53） |
| B4 | 中低 | `MediaProcessor+Image.swift:147-160` | 原列为未修复，2026-11-13 经用户决定修复。目录推理进程以非零状态退出时整组判失败，重试时仍合并推理，一个让引擎崩溃的文件会让整组反复失败。修复：遇到 `processFailed` 时回退到逐张推理，只淘汰自身推理也失败的文件；这类文件在本进程内被记住，重试时单张推理。取消不会触发回退 | `225c098`（#53） |
| V4 | 低 | `MediaProcessor+Video.swift:648-665` | 实测 rife-ncnn-vulkan 不输出百分比，不加 `-v` 时也不输出逐帧信息，所以补帧阶段的进度条一直不动，不符合规格中“AI 各阶段真实帧数进度”。修复：加 `-v`，按每帧的 “… -> … done” 行计数；其他行（包括 CI 桩输出的标记）照常转发 | `0e0d7d6` |
| S3 | 低 | `MediaProcessor+Encoding.swift:199-201, 220-222` | `ProcessRunner` 在启动前被取消时抛 `CancellationError`，而这里只重新抛出 `ProcessorError.cancelled`。取消或退出落在这个窗口时，硬件编码被记为失败；目标恰为 1280×720 时会弹出 CPU 编码回退的模态框，退出流程会卡在等它回答。修复：两处 catch 先把取消重新抛出，且已请求取消时不再弹回退框。窗口只有微秒级，没有确定性测试 | `ca3708e` |
| I1 | 低 | `jgv-cli/main.swift:11-17` | Ctrl-C 之后的任何错误都显示“已取消…临时文件已清理”。模型安装进入提交后会忽略取消，这一阶段的错误（例如“复核失败且回滚未完成”）被这条提示掩盖，不符合规格“取消和极端回滚警告反映真实磁盘状态”。修复：`GenerativeModelInstallError` 按原文输出。没有自动化测试 | `1aa038f` |

## 已确认，但未修复（收益较低或属理论风险）

- **B5 低**：结构审计的并发上限是按组计算的，两路组并行时最多可达 8 路，规格写的是“最多 4 路”。
- **RC4 低**：批次刚结束、正在 `clearSessionArtifacts` 时选择“退出并稍后恢复”，`persistActiveProcessingSession` 可能在清理完成后重新写回记录，下次启动出现一张多余的恢复卡片。不会丢数据。
- **I2 低（理论）**：解压看门狗的遍历持续失败（例如权限为 000 的目录）时错误被吞掉，配额监控实际失效，直到 ditto 写满磁盘才停。**I3**：首装复核失败后隔离的 `.vosr-coreml-failed-*` 从不回收（自检明确要求保留）。**I4**：安装前的备份修剪可能删掉用户恰好选作安装源的旧备份。**I5**：备份持久化失败回滚后，有效的新模型被标成“失效新模型”。**I6**：崩溃后 `$TMPDIR` 中约 1 GB 的解压目录残留。**I7**：ditto 会应用压缩包里的 xattr / ACL / 资源分叉，但不对它们做哈希；建议加 `--norsrc --noextattr --noacl`。
- **V3 低**：管线内审计允许帧数差 ±1，而期望值是精确的，单帧截断的中间 PNG 可能漏检。
- **S5 低**：空闲退出时不取消后台 ffprobe 估算扫描。**S6 低**：超长文件名在提交时 `ENAMETOOLONG`，结果是安全失败。
- **理论项**：`.mappedIfSafe` 读取恢复记录遇到 I/O 错误会 SIGBUS 崩溃，而不是返回 `readFailed`；`writeAtomically` 在 rename 之后若父目录同步失败仍会抛错，导致后续 `ownershipConflict`；`fileExists` 把 EACCES 当作不存在；在 rename 与写日志之间被 kill -9 会产生 `-2` 重复件，这是该设计固有的。

## 复核后排除

- **V5**：单帧视频补帧时 RIFE 读取 `filenames[-1]`。实测内置二进制会打印 “decode image failed”，但输出两帧与输入完全一致，交付正确，不算缺陷。
- RIFE 跨分段帧数与时间轴、0.25 秒之外的分段算术、单写者波次、96 MP 预算、32 GiB / 8 CPU 判定、按输入顺序提交、`ProcessRunner` 的取消、升级与续接竞态、`preparing → committed` 各崩溃点的收敛、模型 marker / RENAME_SWAP 各崩溃点的收敛：均已核对，未发现问题，细节见各提交说明。

## 后续建议

1. 手动运行 UI 冒烟测试（见上方“验证”一节），并手动点一次 RC1 的二次确认框。
2. B3 / B4 已按建议修复（#53），随 v1.6.2 发布。
3. C1 的影响面较大，建议尽快随补丁版本发布。
