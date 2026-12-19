
# 本批：B 批量图片空间预检与回退隔离

分支 `codex/r1-b-image-space`，从 `claude/round-1` 切出。A 批（测试隔离）合并后才开始本批，所以 `jgv-selftest` 不再在 `~/Library/Preferences` 留下文件。运行前后请仍用 `ls ~/Library/Preferences | sort` 比较一次，确认没有新增。

## 现状（已核实）

1. **v1.6.2 的 B3 空间预检只覆盖多张一组的情况。**
   - `MediaProcessor.processBatch`（`Sources/JiGuangVisionCore/MediaProcessor.swift:181-194`）只在 `inputs.count > 1` 时走 `processFaithfulImageGroups`。
   - 分组后，`FaithfulImageScheduling.swift:242-260` 只在 `groupInputs.count > 1` 时调用带空间预检的 `processFaithfulImageBatch`；单张组调用 `processBatchIndividually` → `processSingle` → `processImage`（`MediaProcessor+Image.swift:574` 起）。
   - 单张路径直接创建 `.jgv-image-<UUID>` 工作目录并写中间文件，没有任何空间检查。
   - 预检逻辑在 `MediaProcessor+Image.swift:44-65`：用 `faithfulImageGroupRequiredBytes`（`FaithfulImageScheduling.swift:540-559`）估算，按 4 字节/像素累计源图、推理倍率图、目标倍率图和输出，另加余量；空间不足时以 `ProcessorError.insufficientSpace` 让该组逐文件失败。`insufficientSpace` 不会中止批次（`Models.swift:654-662`）。
   - 结果：2×/3× 使用 4× 模型处理大照片时，每张 192 MP 的推理像素都超过 96 MP 的组上限，每张单独成组，B3 的检查从不生效。直接处理一张图片、或同目录 33 张时的最后一张也一样。
2. **合并推理崩溃后的逐张回退，目录重建失败会中止整批。** `MediaProcessor+Image.swift:224-225` 在逐文件 `do/catch` 之外执行 `try FileManager.default.createDirectory(at: inferenceDirectory, …)`；`runRealESRGAN` 失败时会删除该目录。目录重建失败（磁盘满、共享断开）时错误逃出 `processFaithfulImageBatch`，在 `FaithfulImageScheduling.swift:270-288` 成为批次的 `firstFailure`，后面其他目录的组不再处理。
3. 自检已有可复用的夹具：`Sources/jgv-selftest/FaithfulGroupFailureSelfTests.swift` 用假引擎和 `availableSpaceOverride` 覆盖了 `low-space`、`engine-crash` 等场景（`:232-255` 起）。

## 目标

1. 忠实超分的单张路径在写入任何中间文件之前做同样的空间预检。范围包括：按倍率输出、适配显示器输出，以及调度器分出的单张组。空间不足时：
   - 该文件以现有“临时空间不足”文案失败，不创建工作目录，不调用引擎；
   - 同批其他文件和其他目录照常处理。

   适配显示器路径的估算要按实际推理倍率、目标尺寸和裁切后的源尺寸计算，不要套用按倍率的公式。两条路径共用同一个估算函数，不要复制公式。
2. 逐张回退时，`inferenceDirectory` 重建失败只让本组受影响的文件失败。取消和 `requiresBatchAbort` 的错误仍按原样向上抛。
3. 不改变：
   - 正常情况下的分组、模型、输出像素、命名、提交顺序；
   - `availableSpace` 在两种查询都失败时返回 `Int64.max / 4` 的“容量未知则放行”行为；
   - 旧设置和恢复记录的格式。

## 允许修改的文件

- `Sources/JiGuangVisionCore/MediaProcessor+Image.swift`
- `Sources/JiGuangVisionCore/FaithfulImageScheduling.swift`
- `Sources/JiGuangVisionCore/MediaProcessor.swift`：仅在确有必要时修改。
- `Sources/jgv-selftest/FaithfulGroupFailureSelfTests.swift`
- `CHANGELOG.md`：`[Unreleased]` 段。

## 验收

1. 在 `FaithfulGroupFailureSelfTests` 里新增场景，每个都要在修复前失败：
   - 单张输入、可用空间 1 字节：引擎调用次数为 0，没有残留工作目录，失败信息含“空间不足”。
   - 两张超大图各自成组，其中一个目录空间不足：只有该目录的文件失败。
   - 33 张小图，尾组只剩一张，空间不足：尾组那张失败，前 32 张正常完成。
   - 适配显示器的单张输入、空间不足：引擎调用次数为 0。
   - 引擎先以非零状态退出，回退前重建 `inferenceDirectory` 失败：本组文件逐个失败；另一个输出目录的组用成功的假引擎，照常完成。批次返回完整报告，不抛错。文件操作故障可以用目录权限或可注入的钩子模拟，不要依赖真实磁盘写满。
2. 严格 debug 和 release 构建，两个自检全部通过，报告通过数。
3. `nice -n 10 ./scripts/validate-project.sh` 通过。
4. 不运行 `regression-test.sh` 和真实 GPU 推理，由我合并后运行。

## 不要做的事

- 不改视频分段、生成式、照片保真的空间逻辑。
- 不引入跨组共享的空间预留。这一点记为后续待办，在报告里说明你的看法即可。
- 不改 `Models.swift` 的错误分类和文案。
