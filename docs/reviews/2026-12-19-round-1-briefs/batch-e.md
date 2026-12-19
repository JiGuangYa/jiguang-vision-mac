
# 本批：E 自动更新安装与发布门禁

分支 `codex/r1-e-update-release`，从 `claude/round-1` 切出。A 批合并后才开始本批。运行前后用 `ls ~/Library/Preferences | sort` 比较一次，确认没有新增文件。

## 现状（已核实）

1. **退出时安装可能把已安装的更高版本降级。**
   - `UpdateInstaller.install`（`Sources/JiGuangVisionCore/UpdateInstaller.swift:104-118`）先把暂存包移到 `.<应用名>.update`，再用 `renamex_np(RENAME_SWAP)` 交换。交换前不读取目标位置应用当前的 bundle ID 和 build。
   - `stage()` 只在下载时与运行中进程的 `currentBuild` 比较（`:74-79`）。
   - 场景：旧实例运行期间已暂存 build 153，用户又用其他方式把同一路径的应用换成了 build 154。旧实例退出时，`installReadyUpdateOnQuit()`（`Sources/JiGuangVisionMac/UpdateController.swift:84-92`）会把 153 装回去。
2. **暂存包被消耗后，“已下载”状态不会撤销。**
   - `install` 在 `RENAME_SWAP` 失败时删除 `swapURL`（`UpdateInstaller.swift:113-117`）。此时暂存包已经被移走，等于被删掉了。
   - `restartToUpdate()`（`UpdateController.swift:64-82`）捕获错误后不清空 `readyUpdate`，所以横幅一直显示，再点只会报“找不到文件”。
   - `check()`（`:100-101`）用 `max(currentBuild, readyUpdate?.manifest.build ?? 0)` 判断是否需要下载，所以同一个 build 也不会重新下载。
   - 应用放在不支持 `RENAME_SWAP` 的卷上（例如 exFAT 外置盘）时会稳定触发。
3. **发布脚本的测试源配置不完整时会写进正式目录。**
   - `scripts/publish-update.sh:10-12` 的 `UPDATE_REMOTE_DIR` 和 `UPDATE_FEED_URL` 各自回落到正式默认值。第 50 行按 `feed_url` 读取已发布的 build，第 74-77 行按 `remote_dir` 上传并替换 `update.json`。只设其中一个，读写就会指向不同的源。
   - 脚本只检查 `v$version` 标签存在（`:43-44`），不检查它是否指向 HEAD、工作树是否干净。在标签之后又提交的代码，会以同一个版本号、更大的 build 通过这一层检查。
   - 替换 `update.json` 前，不保存正在发布的旧清单，回滚只能靠手工备份。
4. **语法门禁实际只检查第一个脚本。**
   - `scripts/validate-project.sh:86` 的 `bash -n A B` 只解析 A，B 被当作 A 的参数。
   - `:194` 的 `find … -exec bash -n {} +` 每批也只解析第一个文件。
5. 现有更新自检在 `Sources/jgv-selftest/UpdateSelfTests.swift`。`makeApp`（`:209`）会生成临时应用夹具，`:115` 调用 `install`。

## 目标

1. **安装前复核目标。** `install` 在移动暂存包之前，读取目标应用的 bundle ID 和 `CFBundleVersion`。
   - 目标不存在、bundle ID 不同，或目标 build 不低于暂存 build 时，放弃安装：不移动暂存包、不改动目标，并抛出能区分原因的错误。
   - 退出路径静默跳过；“重新启动以更新”提示“已安装更新的版本，无需更新”，或给出相应原因。
   - 正常升级的行为不变。
2. **暂存包被消耗后撤销就绪状态。**
   - 安装失败、而暂存包已不存在时，清空 `readyUpdate`、隐藏横幅，下一次检查可以重新下载同一个 build。
   - 暂存包仍完好时（例如第一步移动就失败了），保持现状。
   - 管理员安装路径（`installWithAdministratorPrivileges`）本批不改结构，只同样处理失败后的就绪状态。
3. **发布脚本：**
   - (a) `UPDATE_REMOTE_DIR` 和 `UPDATE_FEED_URL` 要么都不设（正式源），要么都设，并且远程目录的最后一级与 feed URL 中 `update.json` 的上一级目录名一致。否则在读取签名密钥、联网之前就报错退出。`UPDATE_SSH_TARGET` 保持可选。
   - (b) 要求 `refs/tags/v$version` 指向 HEAD，并且已跟踪文件没有未提交的修改（`git diff --quiet` 和 `git diff --cached --quiet`）。未跟踪文件不算。
   - (c) 服务器返回 200 时，替换 `update.json` 之前，把下载到的旧清单原样保存为 `dist/update-backups/update-<旧build>-<UTC 时间戳>.json`，并打印路径。`dist/` 已被 git 忽略。
   - 其余行为不变，包括正式 URL、ZIP 命名、清单结构、发布顺序和回读校验。
4. **语法门禁逐个文件检查。** 任一脚本有语法错误时，`validate-project.sh` 失败，并指出是哪个文件。

## 允许修改的文件

- `Sources/JiGuangVisionCore/UpdateInstaller.swift`
- `Sources/JiGuangVisionMac/UpdateController.swift`
- `Sources/jgv-selftest/UpdateSelfTests.swift`
- `scripts/publish-update.sh`
- `scripts/validate-project.sh`
- 新增 `scripts/publish-update-test.sh`，即离线桩测试。在 `validate-project.sh` 里调用它。
- `CHANGELOG.md`：`[Unreleased]` 段。

## 验收

1. 在 `UpdateSelfTests` 里用临时应用夹具新增以下检查，每条都要在修复前失败：
   - 目标换成更高的 build；
   - 目标换成同一 build；
   - 目标的 bundle ID 不同。

   这三种情况下调用 `install` 都应被拒绝，目标内容和暂存包保持原样。正常升级仍然通过。“暂存包已消耗”的判定也要有检查，例如抽出一个可测试的函数。
2. `scripts/publish-update-test.sh` 是离线桩测试。
   - 在临时目录里搭一个最小“项目”：
     - 复制 `publish-update.sh` 到它的 `scripts/` 下；
     - 一个只含 `static let publicKey = "…"` 行的 `Sources/JiGuangVisionCore/UpdateInstaller.swift`；
     - 一个临时 git 仓库，带提交和标签；
     - `dist/` 下的最小应用和 ZIP。可以对这个临时夹具运行 `codesign -s -` 做 ad-hoc 签名，这不属于发布签名脚本。
   - 在 `PATH` 最前面放 `ssh`、`scp`、`curl`、`swift` 的桩。
     - `swift` 桩对 `public-key` 和 `sign` 返回固定值，**绝不读取钥匙串**。
     - 其他桩把调用记录到文件。`curl` 桩按用例返回 404、200 或 500。
   - 覆盖以下用例：
     - 只设 `UPDATE_FEED_URL`；
     - 只设 `UPDATE_REMOTE_DIR`；
     - 两者目录名不一致；
     - 标签不指向 HEAD；
     - 已跟踪文件有修改；
     - 测试源正常发布：ssh、scp 只指向测试目录，旧清单备份已写入；
     - 正式源配置的正常路径。

     前三个用例要断言 ssh、scp 没有被调用。
   - “只设 `UPDATE_FEED_URL`”和“标签不指向 HEAD”这两个用例在修复前必须失败，报告里贴出失败输出。
   - 测试不得连接网络和真实服务器。
3. `validate-project.sh` 的语法门禁：做一份临时副本，故意在第二个脚本里放语法错误，确认门禁失败；在真实仓库上通过。
4. 严格 debug 和 release 构建，两个自检全部通过，报告通过数。
5. `nice -n 10 ./scripts/validate-project.sh` 通过。

## 不要做的事

- 不运行真实的 `publish-update.sh`、`build-app.sh` 和 `update-signing.swift`，不访问钥匙串和更新服务器。
- 不改更新清单的格式、签名算法、正式 feed URL、检查间隔和下载重试策略。
- 不改管理员安装的 shell 命令结构，这一项记为待办。
