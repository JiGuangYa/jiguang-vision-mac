
# 本批：F 生成式模型安装

分支 `codex/r1-f-model-install`，从 `claude/round-1` 切出。A 批合并后才开始本批。运行前后用 `ls ~/Library/Preferences | sort` 比较一次，确认没有新增文件。

## 现状（已核实）

1. **安装前的备份修剪可能删掉用户选中的安装源。**
   - `GenerativeModelInstaller.performInstall`（`Sources/JiGuangVisionCore/GenerativeModelInstaller.swift:505-535`）在恢复中断交换之后、读取安装源之前，就调用 `Self.pruneSupersededBackups(in: destinationParent, keeping: nil)`（`:531-533`）。
   - 修剪函数（`:1243-1274`）在 `keeping` 为空时只保留时间戳最新的一份备份，其余都 `removeItem`。
   - 用户在模型父目录里有两份以上备份，并选择较旧的一份作为安装源（界面的“安装 VOSR 模型包…”或 CLI `install-generative-models <目录>`）时，这份源在安装开始前就被删掉，随后安装因源不存在而失败。
   - 修剪函数本身已经支持 `keeping` 参数。
   - Shell 安装器 `scripts/install-generative-models.sh:390` 也在检查源路径之前调用 `prune_backups ""`。它的修剪函数在 `:286-321`，同样支持“保留指定的一份”。
   - 现有自检 `Sources/jgv-selftest/ArchiveHardeningSelfTests.swift:558-595` 正是依靠“源不存在也会触发修剪”来验证修剪规则。改动后要相应调整这条检查的触发方式，但修剪规则本身的断言要保留。
2. **回滚提示把有效的新模型称为“失效新模型”。** 在 `:1521-1547`，备份目录持久化失败后会原子交换回旧模型，并提示“失效新模型保留在 …”。实际上，这份新模型已经通过了暂存校验（`:1441-1452`），失败的只是持久化，文案会误导用户。
3. **自检把安装目标直接放在 `$TMPDIR` 下。** `Sources/jgv-selftest/GenerativeModelInstallerSelfTests.swift:209-212` 用 `FileManager.default.temporaryDirectory` 下的随机名作安装目标。安装器会在目标的父目录，也就是整个 `$TMPDIR`：
   - 创建 `.jgv-vosr-install.lock`，释放时不删除；
   - 扫描符合命名规则的暂存目录和备份目录，涉及 `:92-104`、`:473-480`、`:527-535`、`:1393-1413`。

## 目标

1. 安装源一定不会被修剪。
   - 修剪时保护：安装源本身；它的真实路径（解析符号链接后）；以及安装源位于某份备份目录内部时的那份备份目录。
   - 建议把普通的历史备份修剪推迟到安装和复核成功之后。这样一来，失败、取消、校验不通过时，不会删除任何备份。
   - 修剪规则不变：最终只保留最新一份可识别的备份，不碰无法识别的名称和符号链接。
   - Swift 安装器和 Shell 安装器行为一致。
2. 回滚提示如实描述：新模型内容已校验，但未能持久化；已恢复旧模型；新模型保留在哪个路径。
3. 自检的所有安装目标都放在各自独占的测试根目录下，例如 `<临时根>/models/vosr-coreml`。测试结束后，外层 `$TMPDIR` 不留锁文件和其他产物。

## 允许修改的文件

- `Sources/JiGuangVisionCore/GenerativeModelInstaller.swift`
- `scripts/install-generative-models.sh`
- `Sources/jgv-selftest/ArchiveHardeningSelfTests.swift`
- `Sources/jgv-selftest/GenerativeModelInstallerSelfTests.swift`
- `CHANGELOG.md`：`[Unreleased]` 段

## 验收

1. 在临时根下建立三份备份，选最老的一份作为安装源。下面每种情形都断言所选源的内容不变，并且在修复前失败：
   - 安装成功；
   - 校验失败；
   - 取消；
   - 通过符号链接别名指向源；
   - 源是备份目录里的子目录。

   安装成功后，修剪仍然只保留最新一份备份。可以复用现有的 `InstallationFileOperations` 注入和小体积伪模型夹具，不需要真实的 681 MB 模型。
2. Shell 安装器：在临时 `HOME` 下运行，`HOME` 指向测试根，绝不能是真实主目录。构造同样的“选择旧备份作安装源”场景，断言源保留。不要用真实模型包。如果完整运行需要真实模型哈希，可以只测修剪和源保护这一段，并在报告里说明测试边界。
3. `GenerativeModelInstallerSelfTests` 改用独占测试根。在一个外层临时目录里放同名哨兵，断言测试结束后外层目录内容保持不变。
4. 严格 debug 和 release 构建，两个自检全部通过，报告通过数。
5. `nice -n 10 ./scripts/validate-project.sh` 通过。

## 不要做的事

- 不读写真实的 `~/Library/Application Support/JiGuang Vision Mac/models`。
- 不运行 `scripts/model-install-lifecycle-test.swift` 等界面驱动，也不运行 `regression-generative.sh`。
- 不改模型清单、哈希、解压参数（I7 记为待办）和安装锁协议。
