
# 本批：A 测试隔离与发布启动探针

分支 `codex/r1-a-test-isolation`，从 `claude/round-1` 切出。

## 现状（已核实）

1. **自检在用户真实的偏好目录留下空文件。**
   - `~/Library/Preferences` 里已有 189 个 `JiGuangVisionMac.SelfTest.<UUID>.plist` 和 138 个 `jgv-selftest-calibration-<UUID>.plist`，每个 42 字节。
   - 来源是 `Sources/jgv-selftest/SettingsAndMediaSelfTests.swift:45-53` 和 `Sources/jgv-selftest/VideoEstimateSelfTests.swift:68-73`。两处每次运行都用随机名创建 `UserDefaults(suiteName:)`，用完调用 `removePersistentDomain(forName:)`，但 cfprefsd 仍会留下 plist 文件。
   - 两个存储类型分别是 `Sources/JiGuangVisionCore/AppSettingsStore.swift:13-50` 的 `AppSettingsStore`，和 `Sources/JiGuangVisionCore/VideoUpscaleEstimate.swift:181-214` 的 `AIUpscaleCalibrationStore`。它们直接依赖 `UserDefaults`。
2. **工具发现会移动用户真实的模型目录。**
   - `ToolLocator.discover()`（`Sources/JiGuangVisionCore/ToolLocator.swift:11-24`）每次都调用 `locateGenerativeModels()`。后者在 `:35-43` 对真实的 `~/Library/Application Support/SnowLeopard Vision Mac/models/vosr-coreml` 调用 `migrateLegacyGenerativeModelsIfNeeded`（`:53-66`），可能 `createDirectory` 并 `moveItem`。
   - `discover()` 的调用方：
     - Core：`MediaProcessor.swift:265`、`MediaProcessor+Probe.swift:8`、`MediaProcessor+VideoAudit.swift:16`；
     - 应用：`AppModel.swift:74` 的属性初始值，以及 `:349`；
     - CLI：`jgv-cli/main.swift:62`；
     - 自检：`ComparisonSelfTests.swift:207,266`、`VideoChunkSelfTests.swift:214`、`CoreConcurrencyReviewSelfTests.swift:218`、`DisplayFitSelfTests.swift:149`、`FaithfulGroupFailureSelfTests.swift:45,156`。

     所以普通自检、CLI `check` 和媒体回归都会经过迁移逻辑，并探测真实的 Application Support。
3. **发布前的启动探针实际启动了完整的应用。**
   - `scripts/verify-app-runtime.sh:50-51` 只设置了 `HOME`、`PATH` 和 `JGV_DISABLE_UPDATES=1`，然后直接运行 `Contents/MacOS/JiGuangVisionMac --jgv-release-launch-probe`，并以“2 秒内没有退出”作为通过。
   - 源码里没有任何地方处理 `--jgv-release-launch-probe`（`rg` 只在该脚本里命中）。所以这一步会创建 SwiftUI 窗口、`AppModel` 和 `UpdateController`，获取实例锁（`JiGuangVisionMacApp.swift:5-25`），读取设置和恢复记录。
   - 实例锁冲突时，`applicationDidFinishLaunching`（`JiGuangVisionMacApp.swift:66-73`）会 `runModal` 一个对话框，抢用户焦点，而进程仍然存活，被判为通过。
   - `scripts/build-app.sh:309-312` 和 `scripts/verify-release-artifacts.sh:188-202` 每次都调用这个探针，所以每次打包或发布都会在前台启动应用。
   - 应用入口是 `JiGuangVisionMacApp.swift:208-209` 的 `@main struct JiGuangVisionMacApp: App`。

## 目标

1. 自检运行前后，`~/Library/Preferences` 的文件清单完全相同。
   - 生产环境的设置键 `JiGuangVisionMac.savedSettings.v1`、旧键迁移，以及校准键 `JiGuangVisionMac.aiUpscaleSecondsPerMegapixel.v1`，读写行为都不变；
   - 用户已有的设置和实测速度照常读取。
   - 建议做法：给两个存储类型引入最小的键值后端协议。生产实现包装 `UserDefaults`，自检使用内存实现；“跨启动恢复”的检查用两个存储实例共享同一个内存后端来覆盖。
2. `ToolLocator.discover()` 变为无副作用的查询。
   - 旧模型目录迁移只在正式应用启动、且已持有实例锁、并且不是界面测试实例（`JGV_UI_SMOKE_TEST_ROOT` 为空）时，显式调用一次。之后用户已有的旧目录仍会像现在一样迁移到新位置。
   - 测试进程不读写用户真实的 `~/Library`。可以提供进程级覆盖，例如环境变量，或注入的搜索根：
     - 让 `jgv-selftest` 在开头声明测试模式；
     - 工具发现只看显式给出的目录、包内资源、可执行文件旁和工作目录下的 `vendor/`，不再回落到真实 Application Support。

     具体方式由你设计，在报告里说明。CLI 的普通用户行为不变，仍能找到已安装在 Application Support 的模型。
3. 发布启动探针不再创建任何窗口，不激活应用，不获取实例锁，不读写设置和恢复记录。
   - 主程序收到 `--jgv-release-launch-probe` 时，在 SwiftUI `App` 和 `NSApplication` 启动之前完成检查并退出，退出码为 0，向标准输出打印一行固定标记。
     - 检查内容：动态库已全部加载（main 之前由 dyld 完成），以及能实例化 Core 中一两个关键类型。
     - 可以考虑改用自定义的 `@main` 入口，再转调 `JiGuangVisionMacApp.main()`。
   - `verify-app-runtime.sh` 改为：
     - 要求进程在超时内以 0 退出，并且输出包含该标记；
     - 在完整隔离的环境里运行：`HOME`、`CFFIXED_USER_HOME`、`TMPDIR` 都指向探针临时根，同时设置 `JGV_DISABLE_UPDATES=1`；
     - 保留现有动态链接错误检测和临时根清理。
   - 不带该参数时，应用的启动行为完全不变。

## 允许修改的文件

- `Sources/JiGuangVisionCore/AppSettingsStore.swift`
- `Sources/JiGuangVisionCore/VideoUpscaleEstimate.swift`
- `Sources/JiGuangVisionCore/ToolLocator.swift`
- `Sources/JiGuangVisionMac/JiGuangVisionMacApp.swift`
- `Sources/JiGuangVisionMac/AppModel.swift`：只改初始化里与工具发现、迁移相关的部分。
- `Sources/jgv-selftest/SettingsAndMediaSelfTests.swift`
- `Sources/jgv-selftest/VideoEstimateSelfTests.swift`
- `Sources/jgv-selftest/main.swift`：只加测试模式声明和新测试的登记。
- 新增的自检文件，例如 `Sources/jgv-selftest/TestIsolationSelfTests.swift`
- `scripts/verify-app-runtime.sh`
- `CHANGELOG.md`：`[Unreleased]` 段。

## 验收

1. **偏好文件。** 这一项不要求“修复前失败”的演示：现有 327 个遗留文件已经证明了问题，**在修复前不要运行 `jgv-selftest`**，以免再留下文件。修复后，在运行 debug 和 release 自检前后各执行一次 `ls ~/Library/Preferences | sort`，用 `diff` 比较，必须没有任何差异。报告里贴出 diff 命令和空输出。
2. **工具发现无副作用。** 新增回归检查：
   - 在临时目录里模拟“用户 Application Support”：放一套四个完整名称的旧模型目录（`VOSRSD2Encoder.mlpackage` 等，可以是空目录加哨兵文件），新目录不存在。
   - 通过你设计的注入方式调用发现逻辑，断言旧目录和哨兵原样保留，新目录没有被创建。
   - 再单独调用显式迁移入口，断言迁移照常完成。
   - 这个检查必须在修复前失败。为了能在修复前运行它而又不调用整个自检，可以先只给它加一个单独的入口参数，例如 `jgv-selftest --only test-isolation`。
3. **启动探针。**
   - 先用纯函数或参数判断的单元检查，确认探针分支在应用启动前生效。
   - 然后在隔离环境下直接运行 debug 主程序：`HOME`、`CFFIXED_USER_HOME`、`TMPDIR` 指向临时根，设置 `JGV_DISABLE_UPDATES=1`，用 `timeout 10` 或等价方式包住：`.build/debug/JiGuangVisionMac --jgv-release-launch-probe`。确认它在 2 秒内以 0 退出并打印标记。
   - **如果你的实现可能让应用在没有生效时启动窗口，必须先通过代码审查和单元检查确认，再运行二进制。** 绝不能在前台启动应用。
   - 再用临时目录里手工组装的最小 `.app`（只放 Info.plist 和 debug 主程序，不签名、不运行 `build-app.sh`）运行一次 `scripts/verify-app-runtime.sh`，贴出输出。
4. 严格 debug 和 release 构建，两个自检全部通过，报告通过数。基线是 703 项，加上新增项。
5. `nice -n 10 ./scripts/validate-project.sh` 通过。

## 不要做的事

- 不删除、不移动 `~/Library/Preferences` 里已有的遗留文件，清理由我来做。
- 不读写真实的 `~/Library/Application Support/JiGuang Vision Mac`、`SnowLeopard Vision Mac`、`~/Library/Caches/com.jiguang.visionmac`。
- 不改变生产环境的设置键名、旧键迁移规则、模型目录位置和迁移结果。
- 不改 `ui-smoke-test.sh` 和其他界面驱动。
