# JiGuang Vision 第 1 轮只读审查报告

审查基线为 `78df611`，其父提交为 `071dcae`，对应已发布的 v1.6.2。审查包含 #51、#53 的修复及当前 Windows 规划文档。

本轮仅做静态审查。没有修改项目文件，没有主动执行构建、测试、应用、发布脚本或网络请求。下文的回归诊断均为后续建议，未实际执行。

## 1. 结论

最值得优先修复的是**自动更新的最终安装安全、恢复记录的持久化边界，以及图片批量调度绕过空间预检的问题**。其中，自动更新在暂存校验完成后仍可能覆盖用户后来安装的更高版本，管理员安装路径也存在正式应用目录暂时消失的窗口。上一轮 #51、#53 解决了主要场景，但单张分组、音轨时长验收、恢复接管等边界仍有明确缺口。测试隔离需要单独作为第一批基础设施修复，因为目前甚至普通图片自检和 `jgv-cli check` 都可能触发真实模型目录迁移。

本次整理了 **20 项主要发现**，另有上一轮遗留项复核、测试隔离清单及待验证疑点。严重程度按潜在后果划分，置信度表示静态证据的充分程度，不代表发生频率。

为缩短位置引用，正文使用以下路径缩写。

| 缩写 | 实际目录 |
|---|---|
| `C/` | `Sources/JiGuangVisionCore/` |
| `M/` | `Sources/JiGuangVisionMac/` |
| `T/` | `Sources/jgv-selftest/` |
| `CLI/` | `Sources/jgv-cli/` |
| `S/` | `scripts/` |

---

## 2. 发现清单

### 高严重程度

### R1-01　高 · 自动更新 · 已验收的更新包和最终被替换的应用均未在安装前复核

**位置**

- `C/UpdateInstaller.swift:49–82,106–143,161–175`
- `M/UpdateController.swift:26–35,64–92,105–129`
- `C/UpdateManifest.swift:33–49`

**触发场景**

1. 用户运行 build 152，应用下载并暂存 build 153。
2. 用户保持旧实例运行，通过其他方式将原安装路径的应用更新到 build 154。
3. 旧实例正常退出，自动安装尚未使用的 build 153。

另一个场景是暂存完成后，更新缓存内某个资源文件因清理、磁盘错误等原因丢失，再选择退出安装。

**影响**

可能将已安装的更高版本降级，或者把原本可运行的应用替换为不完整的版本。普通安装成功交换后会立即删除旧应用，缺少自动回退副本。

**证据与根因**

`stage()` 确实检查 ZIP 长度、Ed25519 签名、bundle ID、build、全部架构、嵌套代码以及适用时的 Team ID。

但通过检查后只返回：

```swift
return StagedUpdate(manifest: manifest, bundleURL: bundleURL)
```

原 ZIP 随后由 `UpdateController.swift:118` 删除。安装时直接移动这个 URL 对应的目录并交换，没有再次确认目录内容，也没有读取现场目标的实际 build。

另外，ZIP 验签读取的文件与 `ditto` 随后按路径打开的文件之间也缺少身份绑定。当前 ad-hoc 分发没有 Team ID，单纯补一次普通代码签名检查不足以证明暂存包仍是之前验签的发布物。

**修复方向与兼容性**

- 保留可验证的发布原件至安装完成，或保留与已验签内容绑定的完整性记录。
- 在目标卷建立独占暂存目录，完成复制后执行最终复核。
- 安装前重新读取目标应用的身份、版本和 build，现场版本不低于待安装版本时中止安装。
- 同时核对内包的 `CFBundleShortVersionString` 和 `LSMinimumSystemVersion` 与清单是否一致。
- 保留可识别的旧版，直到新版成功启动并确认。

可以兼容现有清单和历史设置。旧的未安装缓存允许丢弃后重新下载，不应迁移或改写用户输出。

**回归诊断**

扩展 `T/UpdateSelfTests.swift:115,186–221` 的临时应用夹具。分别在 stage 后删除资源、换入另一个同 build 包、把目标换成更高 build，再调用安装。修复后均应拒绝，目标内容保持不变。正常升级仍通过。

**置信度：高。**

---

### R1-02　高 · 自动更新 · 管理员安装存在应用缺失窗口，失败后的状态也可能无法重试

**位置**

- `C/UpdateInstaller.swift:100–154`
- `M/UpdateController.swift:43–50,64–93,105–112`
- `M/JiGuangVisionMacApp.swift:202–204`

**触发场景**

用户使用 root 所有的安装副本，点击“重新启动以更新”并授权。原应用移动到隐藏备份后，第二次移动因空间不足、跨卷复制失败或进程终止而中断。

普通安装也有独立场景。暂存目录已经移动到应用旁边，但 `RENAME_SWAP` 失败。

**影响**

- 管理员路径可能暂时或持续丢失正式应用入口。
- 跨卷移动可能在正式路径留下未完成的复制。
- 普通路径失败后仍可能反复展示无法安装的“已下载”更新。
- 退出自动安装失败没有明确反馈。

**证据与根因**

管理员安装执行两次独立的 `mv`：

```sh
mv "$app" "$old"
mv "$new" "$app"
```

失败后才尝试移回旧应用，恢复结果没有独立确认。暂存目录与 `/Applications` 也不保证位于同一卷。

普通安装在交换失败时删除 `swapURL`，此时原来的 `update.bundleURL` 已经被移走。控制器捕获异常后未清空 `readyUpdate`，而下一次检查又使用：

```swift
max(currentBuild, readyUpdate?.manifest.build ?? 0)
```

同一个 build 可能因此无法重新下载。

另外，隐藏交换目录采用固定名称。启动清理和安装前清理都没有验证该目录的事务归属。

**修复方向与兼容性**

两种权限路径共享一个安装事务，由具备所需权限的执行者在目标卷内完成准备、复核、原子交换和恢复。为暂存及备份建立事务标记，禁止按固定名称无条件删除。

安装失败须区分仍可复用的暂存包与已消费的暂存包。后者应撤销 ready 状态并允许重新下载。重启发起失败时应保留可恢复状态。

现有应用、设置和媒体文件均无需迁移。

**回归诊断**

将文件操作抽象为可注入实现，在移动完成、交换失败、回滚失败、重新启动失败处注入故障，断言正式应用始终是完整旧版或完整新版。用非提权夹具覆盖事务逻辑，不在真实 `/Applications` 做故障注入。

**置信度：高。**

---

### R1-03　高 · 发布安全 · 测试源配置不完整可能实际发布到生产目录

**位置**

- `S/publish-update.sh:10–12,49–58,74–83`
- `README.md:68`

**触发场景**

为了测试 `vision-e2e`，只设置 `UPDATE_FEED_URL`，没有同时设置 `UPDATE_REMOTE_DIR`。测试清单返回 404，脚本认为服务器当前 build 为 0。

**影响**

实际上传和替换清单的操作仍指向生产目录。脚本最后可能报告失败，但此时生产更新源已经改变。相反，只设置远程目录时又会使用生产清单作为版本基准。

**证据与根因**

读取地址和写入地址各自独立使用生产默认值：

```sh
remote_dir="${UPDATE_REMOTE_DIR:-/var/www/updates/vision}"
feed_url="${UPDATE_FEED_URL:-https://apps.jiguang.fun/updates/vision/update.json}"
```

第 50 行读取 `feed_url`。第 74–77 行按 `remote_dir` 上传并切换清单。第 79–83 行才回读验证。

此外，多个发布进程共用 `.update.json.tmp`，递增 build 检查发生在远程提交锁之外。两个发布者同时通过旧 build 检查时，较旧发布可能后落盘，或取走另一个发布者的临时清单。

**修复方向与兼容性**

- 将目标定义为完整配置组，明确区分正式源与测试源。
- 仅覆盖 URL 或目录时拒绝执行，且在读取签名密钥和远程写入之前检查。
- 远程加发布锁，在锁内重新检查 build。
- ZIP 先上传到唯一临时文件，验证后再发布到最终名称。
- 保留上一份清单和版本化历史清单。

保持现有生产 URL、ZIP 命名和客户端清单结构。

**回归诊断**

使用临时目录中的 `curl`、`scp`、`ssh` 和签名命令桩，模拟 404、500、测试源单边配置、并发两个 build、远程复制失败。断言测试源配置错误时生产目录零写入，失败时原清单仍完整。

**置信度：高。**

---

### R1-04　高 · 测试隔离 · 工具发现会在普通自检和媒体回归期间迁移真实模型

**位置**

- `C/ToolLocator.swift:11–65`
- `C/MediaProcessor.swift:261–275`
- `M/AppModel.swift:74,165–198`
- `CLI/main.swift:61–75`
- `T/ComparisonSelfTests.swift:207,266`
- `T/DisplayFitSelfTests.swift:149`
- `T/FaithfulGroupFailureSelfTests.swift:45,156`
- `T/CoreConcurrencyReviewSelfTests.swift:218`

**触发场景**

真实账号保留完整的旧版 SnowLeopard VOSR 模型目录，新版模型目录尚不存在。此时运行普通图片自检、视频探针，或者只执行工具检查。

**影响**

测试可能创建真实 Application Support 子目录，并把旧模型移动到新版目录。即使测试只使用 FFmpeg 或 Real-ESRGAN，也会经过此逻辑。

**证据与根因**

`ToolLocator.discover()` 每次都调用 `locateGenerativeModels()`。后者在筛选候选目录之前执行：

```swift
migrateLegacyGenerativeModelsIfNeeded(from: legacy, to: current)
```

迁移内部调用 `createDirectory` 和 `moveItem`。

`JGV_GENERATIVE_MODELS_DIR` 只增加一个优先候选，没有阻止真实用户目录解析和迁移。`JGV_UI_SMOKE_TEST_ROOT` 也没有传入这一层。`AppModel` 的 `toolStatus` 属性初始化早于实例所有权和测试配置检查。

**修复方向与兼容性**

- 工具发现改为无副作用查询。
- 旧模型迁移放到生产启动流程，在获得实例所有权后显式执行。
- 统一注入工具、模型、Application Support、缓存及临时路径。
- 测试模式禁止回退到真实用户目录，即使测试模型目录缺失也应返回缺失状态。

生产环境继续支持旧模型迁移，保持用户已有模型和设置不变。

**回归诊断**

在两个独立的临时目录中模拟真实目录与测试目录。前者放置四个完整名称的旧模型目录和哨兵文件。执行工具发现、图片检查、视频探针和明确模型覆盖。断言模拟真实目录从未被探测或修改，并单独验证生产迁移入口。

**置信度：高。**

---

### R1-05　高 · 模型安装 · 安装前修剪可能删除用户选择的安装源

**位置**

- `C/GenerativeModelInstaller.swift:515–535,1244–1274`
- `M/AppModel+GenerativeModels.swift:7–16`
- `CLI/main.swift:42–48`
- `S/install-generative-models.sh:290–322,383–406`
- `T/ArchiveHardeningSelfTests.swift:561–595`

**触发场景**

模型父目录中存在两份符合备份命名规则的历史模型。用户希望恢复较老的一份，通过界面或 CLI 选择该目录作为安装源。

**影响**

较老的模型目录可能被直接删除，随后安装因源不存在而失败。新旧模型存在差异或用户希望保留特定版本时，属于实际数据损失。

**证据与根因**

Swift 安装器先执行：

```swift
Self.pruneSupersededBackups(in: destinationParent, keeping: nil)
```

之后才读取 `source.resourceValues`。修剪器只留最新备份，其他匹配目录通过 `removeItem` 删除。

Shell 安装器也在检查源目录之前调用 `prune_backups ""`。

现有自检还明确要求不存在的安装源触发旧备份删除，因此需要同步修改测试期望。

**修复方向与兼容性**

安装前先确认并保护源，保护范围包括真实路径、同一文件标识和包含源的备份目录。建议将普通历史备份修剪推迟到安装及复核成功之后。

旧备份格式继续识别。失败安装不应删除用户选中的源或其他尚需恢复的历史记录。

**回归诊断**

建立三份临时备份，选择最老的一份作为源，分别测试成功、校验失败、取消、别名路径和备份子目录。所有场景均须保证所选源内容不变。

**置信度：高。**

---

### R1-06　高 · 输出提交 · 非排他重命名卷上的占名回退仍有覆盖窗口

**位置**

- `C/ProcessingRecovery.swift:1115–1165`
- `C/DurableFileSystem.swift:33–60,147–163`
- `PRODUCT_STATUS.md:15`
- `README.md:89`

**触发场景**

在 exFAT、FAT32 或返回 `ENOTSUP` 的网络文件系统输出。程序成功创建空占位文件，随后其他文件管理程序、同步程序或写入者替换了该路径，或者向占位文件写入内容。

**影响**

程序后续的普通重命名可以覆盖已经变化的目标。若在占名和替换之间崩溃，还会留下带正式结果名称的零字节文件。

**证据与根因**

第 1138–1148 行排他创建、读取占位身份、关闭描述符。第 1151 行直接执行普通 `rename`。占位身份检查只在重命名失败之后进行。

此外，第 1160 行：

```swift
if isOwnPlaceholder || statusError != 0
```

意味着 `fstat` 失败时，即使无法确认归属也会尝试删除目标路径。

现有方案能够保护遵守相同占名协议的并发提交者。上述问题需要额外写入者介入，发生概率较低，但不满足对任意既有文件的绝对不覆盖承诺。

**修复方向与兼容性**

按卷能力选择可靠提交原语。对于缺少排他重命名的卷，需要明确排他创建、完整成品可见性和异常中断后的取舍。

不要仅增加一次 `lstat` 再普通 `rename`，两者之间仍有窗口。在无法保证归属时禁止删除目标。既有正常成品和编号策略保持不变。

**回归诊断**

使用文件系统观察器注入 `ENOTSUP`，在普通重命名前将占位路径替换为含已知字节的哨兵文件，再分别注入 `fstat` 失败和重命名失败。断言哨兵内容始终保留。后续另做独立磁盘映像串行回归。

**置信度：高，现实发生频率较低。**

---

### 中严重程度

### R1-07　中 · 图片批量 · #53 的磁盘空间检查漏掉单张组

**位置**

- `C/FaithfulImageScheduling.swift:154–159,242–260,473–509,540–559`
- `C/MediaProcessor.swift:181–194,205–235,389–397`
- `C/MediaProcessor+Image.swift:44–65,574–626`
- `T/FaithfulGroupFailureSelfTests.swift:232–255`

**触发场景**

- 批量处理多张 1200 万像素照片，使用原生 4× 模型。单张推理像素为 192 MP，每张都会独立成组。
- 或同一目录有 33 张小图片，最后一组只剩一张。
- 或直接处理一张照片。

输出卷剩余空间不足。

**影响**

最需要空间保护的大图可能直接开始推理，直至工具写入失败或磁盘被写满。已有剩余空间不足自检无法覆盖这些路径。

**证据与根因**

`faithfulImageSchedulingJobs()` 明确允许超大单图作为独立组。但分派时只有 `groupInputs.count > 1` 才调用包含空间预检的 `processFaithfulImageBatch()`。

单张组则调用 `processBatchIndividually()`，最终进入 `processImage()`，直接创建工作目录和中间文件。

另有两个相关边界：

- 不同输出目录位于同一卷时，两个并发组分别读取可用空间，没有共享预留。
- `availableSpace()` 两种查询都失败时返回 `Int64.max / 4`，实际相当于放行未知容量。

**修复方向与兼容性**

将空间预算检查下移到所有实际写入路径共享的入口。按推理倍率、目标尺寸和实际处理阶段估算，单张及显示器适配路径也应覆盖。并发组按卷合并预留，区分未知容量与足够容量。

不改变模型、输出像素、命名和历史设置。

**回归诊断**

复用 `availableSpaceOverride`，覆盖单图、33 张尾组、两张超大图各自成组、不同目录同卷并行。令可用空间为 1 字节，断言引擎调用次数为零，失败归属正确，其他正常目录仍能继续。

**置信度：高。**

---

### R1-08　中 · 图片批量 · #53 逐文件回退遇到目录重建失败仍会中止整批

**位置**

- `C/MediaProcessor+RealESRGAN.swift:57–60`
- `C/MediaProcessor+Image.swift:79–87,202–249`
- `C/FaithfulImageScheduling.swift:242–295`

**触发场景**

合并推理进程异常退出，同时输出盘变满、网络共享失效或者工作目录无法重新创建。后面的其他目录仍然可写。

**影响**

这一组的局部磁盘故障会重新变成批次级错误，后面的正常目录可能无法开始。继续处理时可能重复遇到相同故障。

**证据与根因**

`runRealESRGAN()` 的失败清理删除了 `inferenceDirectory`。回退到单张处理前，第 225 行执行：

```swift
try FileManager.default.createDirectory(
    at: inferenceDirectory, withIntermediateDirectories: true
)
```

该操作位于逐文件 `do/catch` 之外。初次建立工作目录已经有错误隔离，回退重建缺少同样处理。

**修复方向与兼容性**

将回退目录准备失败转换为受影响文件的失败结果，保留取消和恢复检查点错误的全局传播。正常处理结果不变。

**回归诊断**

引擎桩先返回非零，再利用文件操作注入使目录重建失败。另一个输出目录使用成功桩。断言首组逐文件失败，后组成功，批次返回完整报告。

**置信度：高。**

---

### R1-09　中 · 视频验收 · #51 修正视频起点后，音轨时长仍按未偏移的视频长度验收

**位置**

- `C/MediaProcessor+Probe.swift:36–52`
- `C/MediaProcessor+Video.swift:774–778,962–1001`
- `C/MediaProcessor+VideoAudit.swift:131–164`

**触发场景**

构造恒定帧率视频：

- 容器起点为 0 秒。
- 视频轨从 1 秒开始，持续 10 秒。
- 音轨从 0 秒开始，持续 11 秒。

执行补帧或者视频超分。

**影响**

正确封装且音画对齐的结果可能被判定为音轨时长漂移，长任务在最终验收阶段失败。

**证据与根因**

#51 增加了视频输入偏移，并正确使用：

```swift
"-t", formatDecimal(offset + outputDuration)
```

该例中的封装截止点为 11 秒。

但验收代码仍使用：

```swift
let expectedDuration = min(inputDuration, output.duration)
```

`output.duration` 优先来自视频流自身的时长，即 10 秒。正确的 11 秒音轨与期望值相差 1 秒，超过 0.35 秒容差。

**修复方向与兼容性**

以统一时间轴计算每条音轨与实际封装时间区间的交集。同时区分明确报告的音轨时长与容器时长估算。

保留现有正常音画同步行为，不修改旧输出。

**回归诊断**

先直接使用两份合成 `MediaProbe` 测试 `audioTimelineIssue`。覆盖音轨先开始、后开始、跨越视频尾部、短音轨和无偏移。再用合成 CFR 媒体做端到端 FFmpeg 验收。

**置信度：高。**

---

### R1-10　中 · 视频空间 · 8 帧保底和开放尾段仍能突破用户预算

**位置**

- `C/MediaProcessor+Video.swift:135–151,215–229,504–529,731–754,1035–1059`
- `T/CoreConcurrencyReviewSelfTests.swift:183–205`
- `C/Models.swift:342`
- `M/WorkspaceInspector.swift:445–449`

**触发场景**

1080p60、4× 超分加 4× 补帧，将分段空间设为 2 GB。输出盘可用容量足以通过 8 帧检查。

另一个场景是缺少可靠 `nb_frames` 的视频，源时长估算偏小，最后一段包含超出计划的实际帧。

**影响**

分段实际估算可以明显超过用户设定值。长视频还会累计已编码分段，接近磁盘容量时，首轮空间检查不足以保证后续封装成功。

**证据与根因**

现有自检已经给出每个源帧约 363 MB 的场景。8 帧约需 2.90 GB，超过 2 GB 设置，也超过该自检使用的 1 GB。

代码使用最少 8 帧，只检查 `minimumRequired <= availableBytes × 0.8`，没有要求其同时满足用户预算。

最后一个 `videoChunkFrameRange` 的 `frameCount` 为 `nil`。没有明确源帧数时，尾段提取量没有上限检查。

**修复方向与兼容性**

明确用户设置是硬上限还是目标预算。如果作为上限，8 帧放不下时应拒绝或支持更小的安全分段。尾段可继续拆分，避免错误估算导致一次提取全部剩余帧。

增加每段实际剩余空间复核，为分段视频和最终封装预留容量。保留既有设置值和正常输出时间轴。

**回归诊断**

扩展 V1 自检，覆盖 1 GB、2 GB、6 GB、低可用容量，以及低估帧数的开放尾段。检查规划字节、实际提取帧数和封装预留。

**置信度：高。**

---

### R1-11　中 · 视频与 CLI · 未受限数值转换可崩溃，错误参数还会静默使用默认值

**位置**

- `CLI/main.swift:182–208,379,388,459`
- `C/MediaProcessor+Probe.swift:28–45,240–257`
- `C/MediaProcessor+VideoAudit.swift:20–21,72`
- `C/VideoUpscaleEstimate.swift:145–150`

**触发场景**

- `audit-video` 的 `--expected-fps` 使用 `1e300` 或正无穷，没有提供 `--expected-frames`。
- `--expected-frames` 使用 `-9223372036854775808`，实际成品有明确帧数。
- `--fps-factor` 或 `--chunk-gb` 输入非数字字符串。
- 视频探针返回异常大的可解析 `DURATION` 标签。

**影响**

前两类输入可能触发 Swift 数值转换或整数算术陷阱，CLI 直接崩溃。后两项错误参数会分别回落到 2× 和 6 GB，可能生成用户没有要求的结果。

**证据与根因**

CLI 只检查 `expectedFPS > 0`，没有检查有限性和转换范围。审计随后执行：

```swift
Int((inputProbe.duration * expectedFPS).rounded())
```

帧数验收还执行 `abs(result.frameCount - expectedFrameCount)`。

视频探针即使有明确 `nb_frames`，仍然先无条件计算估算值。`parseClockDuration()` 对小时上限和乘法结果缺少限制。

**修复方向与兼容性**

集中实现有限、正数、可表示范围检查，避免不必要的估算。所有显式提供但无法解析的参数返回明确错误，仅在参数缺省时使用默认值。

合法命令、旧设置和正常视频保持相同行为。

**回归诊断**

用 CLI 子进程桩检查异常参数返回明确非零状态且没有信号退出。用合成 ffprobe JSON 覆盖极端时长、非有限数字、已报告帧数和超范围帧数。

**置信度：高。**

---

### R1-12　中 · 元数据 · CLI 接受图片 `--strip-metadata`，生成式 PNG 仍复制原图属性

**位置**

- `CLI/main.swift:327–330,399–418,453–463`
- `C/MediaProcessor+Image.swift:498–555,789–795`
- `C/GenerativeImageProcessor.swift:645–664`
- `M/WorkspaceInspector.swift:116,128–135`

**触发场景**

使用 CLI 对带有 PNG 文本属性或其他可复制元数据的图片运行生成式重绘，明确传入 `--strip-metadata`，输出 PNG。

**影响**

用户可能认为输出已经移除来源元数据，但该参数没有进入生成式图片写入流程。实际可保存的属性取决于 ImageIO 和编码格式。

**证据与根因**

CLI 对所有模式接受 `--strip-metadata` 并设置 `preserveMetadata = false`。

生成式处理调用没有传这个值。`writePNG` 无条件读取原始属性：

```swift
properties = sourceProperties
```

随后只覆盖方向、宽度和高度。PNG 成品直接复用暂存图。

GUI 则在视频模式下才显示元数据开关。

**修复方向与兼容性**

选择并统一清晰的参数语义。图片暂不支持时，CLI 明确拒绝该选项。若支持，则在写出时采用允许保留的颜色和尺寸属性清单，移除来源文本、拍摄信息及其他不需要的属性。

默认参数下的历史行为可保留。不得改写既有成品。

**回归诊断**

使用合成 PNG，写入唯一的非个人信息标记。检查设置关闭后，输出属性中不再包含标记，并确保颜色配置、尺寸与方向仍正确。将属性构造抽出即可进行无 GPU 自检。

**置信度：高，具体哪些属性实际保留下来需要格式实测。**

---

### R1-13　中 · 异常恢复 · 完整快照可能丢弃暂时无法读取的增量日志

**位置**

- `C/ProcessingRecovery.swift:288–307,423–461,682–685`
- `M/AppModel+Recovery.swift:324–338,410–425`
- `T/CoreConcurrencyReviewSelfTests.swift:366–426`

**触发场景**

工作线程已经成功追加某个完成项，但界面尚未收到该事件。用户请求退出。此时 journal 因暂时读取错误无法打开，但基线所在目录仍然可写。

**影响**

已持久化的完成项可能被旧内存快照覆盖。进程若在随后再次保存之前中断，恢复时可能重复处理并生成 `-2` 成品。工作目录记录也可能丢失。

**证据与根因**

#51 的快照合并使用：

```swift
if let entries = try? journalEntriesUnlocked() {
    snapshot = Self.mergingJournalEntries(entries, into: session)
}
```

即使读取失败也继续 `saveUnlocked(snapshot)`，后者成功写基线后删除 journal。

清理范围合并同样使用 `try? loadUnlocked()`，失败后只使用调用方提供的会话。

该逻辑有明确的快照修复意图，但没有区分“无法追加”“暂时无法读取”和“当前内存已经包含全部确认事件”。

**修复方向与兼容性**

普通快照遇到读取错误时禁止丢弃 journal。单独设计修复入口，只有确认内存状态完整或已经保留原始证据时才允许重建。

维持既有 JSON/JSONL 格式，原有恢复记录继续可读。

**回归诊断**

在已有基线和已追加完成项的夹具中，注入 journal 读取 `EIO`，允许目录写入。用落后的快照尝试保存，随后解除故障并重新加载。断言完成项、工作目录和原日志证据没有丢失。

**置信度：高。**

---

### R1-14　中 · 异常恢复 · 语法完整但字段缺失的 journal 条目被静默忽略

**位置**

- `C/ProcessingRecovery.swift:125–163,288–305,327–336,517–529`
- `T/RecoverySelfTests.swift:529–563`
- `README.md:93`

**触发场景**

一个合法的恢复基线对应如下语法完整的日志条目，UUID 与基线一致，但 `completed` 缺少 `output`：

```json
{"sessionIdentifier":"对应的有效 UUID","kind":"completed","input":"file:///tmp/a.png"}
```

或者 `workDirectory` 条目缺少 `directory`。

**影响**

恢复流程可能把损坏的完成记录视为正常日志，从而重复处理输入，或遗漏暂存目录清理。用户得不到损坏提示。

**证据与根因**

`input`、`output` 和 `directory` 均声明为可选值，由合成 `Codable` 解码。缺字段不会使解码失败，之后应用日志时：

```swift
guard let input, let output else { return }
```

合并快照时也直接跳过。这类损坏无法进入现有的解码失败归档流程。

**修复方向与兼容性**

按 `kind` 实施字段组合校验，完整但语义无效的条目抛出 `DecodingError`。继续只忽略语法未结束的最后半行。

现有合法 journal 无需改写。

**回归诊断**

分别构造两种 kind 缺字段、错误字段组合、有换行和无换行的完整 JSON，再与合法无换行条目、实际截断半行对照。损坏记录应报告归档，合法记录应成功回放。

**置信度：高。**

---

### R1-15　中 · 异常恢复 · 接管后旧工作目录会被 journal 重新加入

**位置**

- `C/ProcessingRecovery.swift:320–337,423–440,762–813`
- `M/AppModel+Processing.swift:72–109`
- `T/CoreConcurrencyReviewSelfTests.swift:113–135`

**触发场景**

旧任务包含外置盘 A 上的素材和本地素材 B。A 的工作目录只写入了 journal。恢复时 A 已挂载，但原素材已移除。程序清理 A 的暂存目录，准备只处理 B。

接管完成后用户拔掉 A，再完成 B。

**影响**

恢复记录可能仍引用已经清理的 A 盘路径，批次最后清理时重新报外置磁盘缺失，导致多余的恢复提示和阻塞。

**证据与根因**

`prepareSessionForResume()` 删除工作目录但刻意保留原基线和 journal。

随后界面生成没有旧 `workDirectories` 的接管快照。调用普通 `save()` 时，`mergingJournalEntries()` 对同一 UUID 的 `.workDirectory` 无条件执行：

```swift
merged.registerWorkDirectory(directory)
```

而离线卷计算包含 `session.workDirectories`。

这是 #51 快照合并与恢复清理两项修复组合后的新边界。

**修复方向与兼容性**

区分活动任务快照与已停止任务的接管快照。后者在锁内完成清理确认和接管，禁止重新并入已经确认清理的工作目录。

保留所有仍需要清理的目录，历史会话格式不变。

**回归诊断**

建立仅在 journal 中存在工作目录的旧会话，执行 `prepareSessionForResume` 和真实接管保存，再加载。断言已清理目录不在记录中，模拟移除其挂载点后，剩余任务仍可完成和清理。

**置信度：高。**

---

### R1-16　中 · 异常恢复 · 恢复准备后文件消失，提示用户点击已隐藏的按钮

**位置**

- `M/AppModel+Processing.swift:45–71`
- `M/AppModel+Recovery.swift:8–20,31–96`
- `M/AppModel.swift:261–285`
- `M/ContentView.swift:420–431`
- `C/ProcessingRecovery.swift:27–35`

**触发场景**

点击“恢复任务”，队列已准备完成。随后删除、移动其中一个待恢复文件或已完成输出，再点击“继续处理剩余 N 项”。

**影响**

程序拒绝接管，并提示重新点击“恢复任务”刷新队列，但当前界面已经隐藏该按钮。用户可能只能还原文件、重启应用或放弃任务。

**证据与根因**

接管预检失败时直接返回 `false`，没有解除已准备状态。

界面只在 `!isTaskConfigurationLocked` 时展示恢复按钮。锁定判断只比较任务模式、设置及队列路径，并不检查文件当前是否存在。

此外，恢复准备时会以过滤后的会话替换内存恢复卡片。简单再次调用现有恢复函数也不一定能找回已过滤但后来重新出现的文件。

**修复方向与兼容性**

提供“重新读取恢复记录”入口，重新从磁盘加载同一任务并检查路径。读取成功后再替换内存状态，检查失败保留原状态。

不主动清除旧基线、已完成输出或用户设置。

**回归诊断**

对隔离的 AppModel 和恢复存储执行准备、删除文件、开始失败、刷新、重新准备。断言刷新动作始终可用，旧记录保留，最终剩余队列准确。

**置信度：高。**

---

### R1-17　中 · 批量队列 · “仅重试失败项”会覆盖后来加入的素材

**位置**

- `M/AppModel+Processing.swift:22–36,213–215`
- `M/AppModel+Inputs.swift:73–106,118–134`
- `M/ContentView.swift:490–497`
- `M/JiGuangVisionMacApp.swift:246–248`

**触发场景**

1. 图片 A 处理失败。
2. 用户追加图片 B。
3. 用户在处理详情或菜单中选择“仅重试失败项”。

也可在失败后手动移除 A，再执行重试。

**影响**

B 从待处理队列消失，或者已经移除的 A 又被加入。源文件不会被删除，但用户整理好的队列会丢失。

**证据与根因**

重试可用性主要依赖历史 `failedItems` 与当前媒体类型。重试动作直接执行：

```swift
selectedFiles = retryInputs
```

普通增删素材没有同步更新历史失败项。任务结束又会用本次失败列表覆盖当前队列。

**修复方向与兼容性**

独立重试动作应限制在当前队列仍与失败队列一致时，或者显式保存其他排队素材，并在重试结束时合并。手动移除的失败项不应自动复活。

现有正常的“部分失败后只重试失败项”行为保持不变。

**回归诊断**

无界面状态测试覆盖失败后追加、移除、切换媒体族、重试成功及再次失败，断言未参与重试的素材始终保留。

**置信度：高。**

---

### R1-18　中 · 导入边界 · 更换输出目录不会过滤暂存的另一类媒体队列

**位置**

- `M/AppModel.swift:8–25,64–67`
- `M/AppModel+Inputs.swift:256–322`
- `C/MediaFileDiscovery.swift:137–162`
- `PRODUCT_STATUS.md:13`
- `README.md:85`

**触发场景**

1. 从文件夹扫描图片，扫描结果包含一个尚未被设为输出目录的 `results` 子目录。
2. 切换到视频模式，图片队列被停放。
3. 将输出目录改为该 `results` 目录。
4. 切回图片模式。

**影响**

本应从扫描结果排除的软件输出仍留在图片队列，可能再次放大已有成品，消耗时间和磁盘空间。

**证据与根因**

`applyChangedOutputDirectoryBoundary()` 只过滤当前 `selectedFiles`。

`swapSelectedQueue()` 恢复另一类队列时只检查媒体类型，并恢复原来的扫描来源标记，没有重新应用当前输出目录边界。

**修复方向与兼容性**

输出目录变化时同时更新两个停放队列，或在每次恢复队列时重新应用扫描边界。继续保留用户明确手选文件的例外。

不删除任何历史结果文件。

**回归诊断**

创建临时图片和视频树，分别测试两条切换方向、真实路径和符号链接路径，同时加入一个明确手选的输出文件，断言只移除扫描发现的条目。

**置信度：高。**

---

### R1-19　中 · 显示器适配 · 历史图片保护框会禁用其他图片的显示器适配

**位置**

- `M/AppModel+PhotoFidelity.swift:20–36`
- `M/AppModel+Inputs.swift:118–144`
- `M/AppModel.swift:45–71,371–380`
- `M/WorkspaceInspector.swift:335–348,421–427`
- `C/Models.swift:302–307,316–324,384–387`

**触发场景**

对图片 A 设置手动保护框并处理完成。清空队列，或者自动完成后改为图片 B。将 AI 强度恢复到 100%，关闭文字保护，再选择“适配显示器”。

**影响**

适配显示器仍然被禁用。界面只提供清除当前素材保护框的入口。如果 A 已移动或删除，用户可能需要重加旧素材或重置全部设置才能恢复该功能。

**证据与根因**

UI 和 Core 校验都检查整个持久化列表：

```swift
imageProtectionSelections.contains { !$0.rectangles.isEmpty }
```

而真正执行照片保真处理时，`requiresPhotoFidelityProcessing(for:)` 按当前输入路径查找。

清空队列没有清除历史保护框，且这些框会随设置保存。当前模型还对累计选区文件数实行 128 项限制。

**修复方向与兼容性**

按本次活动输入判断保真选项冲突。增加管理历史保护框的入口，允许删除已经不再使用的记录。

不要在升级或清空队列时无提示清除旧框。旧恢复任务继续使用保存时的完整处理配方。

**回归诊断**

建立 A 的保护框，切换到 B，验证 B 可以适配显示器。再重新加入 A，验证相关冲突和原保护框仍然有效。覆盖历史列表接近 128 的情况。

**置信度：高。**

---

### 低严重程度

### R1-20　低 · 结果对比 · 等大小、等修改时间的文件替换可能返回旧图

**位置**

- `C/ComparisonImagePipeline.swift:100–110,164–198`
- `M/WorkspaceMediaLoader.swift:25–47`
- `M/WallpaperSetter.swift:32–40,73–89`

**触发场景**

打开结果对比，随后通过外部工具原子替换结果文件。新旧文件长度相同，修改时间被保留。再次请求相同分辨率的对比图。

**影响**

对比画面可能显示旧内容。用户接着选择设置壁纸时，壁纸接口按路径读取当前文件，实际壁纸可能与预览画面不一致。

**证据与根因**

结果对比缓存身份仅由以下字段组成：

```swift
path | fileSize | modificationDate
```

普通素材预览的 `WorkspaceSourceRevision` 已经使用设备、inode、修改时间和状态变化时间，能够识别更多文件替换情形。

**修复方向与兼容性**

复用一致的文件版本标识，异步解码结束时再次确认版本。文件身份不可获取时避免复用不可靠缓存。

只影响内存缓存，不修改成品和用户壁纸设置。

**回归诊断**

在临时目录生成尺寸相同、内容不同、长度相同的两张图片，保留时间戳完成原子替换。保持旧 raster 的强引用，再请求相同尺寸，断言返回新像素。壁纸侧使用现有测试 workspace。

**置信度：高，触发条件相对少见。**

---

### 2.1 其他明确问题与文档差异

以下问题证据充分，但适合搭配相关批次处理。

| 编号 | 严重程度、位置 | 触发场景、影响与根因 | 修复及回归建议 |
|---|---|---|---|
| R1-21 | 中 · 模型下载。`M/AppModel.swift:353–355`、`M/WorkspaceInspector.swift:608–618`、`M/ContentView.swift:610,632` | 新建不含模型资产的 Latest Release 后，VOSR 下载按钮进入错误页面。统一使用 `releases/latest`，而模型仅在 v1.5.0 | 分离通用发行页与模型发行页，固定模型版本或资产地址。保留已有安装和校验值。静态检查两个入口的 URL。置信度高 |
| R1-22 | 中 · 发布门禁。`S/release-version.sh:12–23`、`S/publish-update.sh:28–47` | 当前 HEAD 采用默认算法会得到 1.6.2/build 153，现有 v1.6.2 标签已满足发布脚本的存在性检查。即使这是只有 Windows 规划的开发提交，也可能通过这一层门禁 | 生产发布校验标签指向、源码修订、工作树和产物来源，允许明确声明的特殊构建。临时 Git 夹具覆盖标签后追加提交、同版本不同 build。既有发行版不变。置信度高 |
| R1-23 | 中 · 发布产物。`S/build-app.sh:43–48,298–349` | 新 app 替换成功后 ZIP 移动失败，可能形成新 app 配旧 ZIP。旧 ZIP 没有成对备份，失败路径也可能残留验证及 staging 目录 | 成对保留并验证产物，提交失败恢复原组合，跟踪本次创建的所有临时目录。模拟第 2 次移动失败和最终验签失败。旧产物保持完整。置信度高 |
| R1-24 | 中 · 模型 Shell 安装器。`S/install-generative-models.sh:250–266,451–465` | 缺少 `/usr/bin/lockf` 时直接无锁运行。替换使用两次 `mv`，安装后复核失败仅报错，可能留下缺失或不合格的正式模型 | 优先复用 Swift 安装器的锁和事务。兼容原有模型及备份目录。以临时模型树注入中断和后验失败。置信度高 |
| R1-25 | 低 · 脚本语法门禁。`S/validate-project.sh:86,194`、`README.md:167,181` | `bash -n A B` 只解析 A，B 是脚本参数。`find ... -exec bash -n {} +` 每批也只解析首个文件。后面的语法错误可漏检 | 逐文件执行语法检查并汇总失败。用两个临时脚本，第二份故意包含语法错误。与历史数据无关。置信度高 |
| R1-26 | 低 · 估时。`M/AppModel+VideoEstimate.swift:8–33` | 同一路径覆盖为另一段视频后，缓存仍按 URL 命中，切换模型或重新估算可能继续使用旧帧数。只统计前 500 个文件 | 缓存附加文件版本，明确标注抽样范围。用两个帧数不同的合成视频或 ffprobe 桩测试同路径替换。保留校准历史。置信度高 |

#### 文档需要同步修正的地方

| 文档 | 当前不一致 |
|---|---|
| `PRODUCT_STATUS.md:11`、`README.md:85` | 600 帧是计划上限，开放尾段没有同等的强制上限。 |
| `PRODUCT_STATUS.md:14`、`README.md:87` | 单张组缺少推理前磁盘检查。结构审计的四路限制实际按组计算。并行目录组内部有序，但跨目录的物理提交没有统一顺序屏障。 |
| `PRODUCT_STATUS.md:15`、`README.md:89` | 非排他卷通过两步占名和替换完成。README 的一次内核调用及异常退出不留正式文件的表述过强。 |
| `PRODUCT_STATUS.md:16`、`README.md:93` | 暂时无法读取 journal 时的快照行为、完整但缺字段的日志、退出时估算子进程都有例外。 |
| `PRODUCT_STATUS.md:17,44`、`README.md:30,189` | 同版本 Release 提供 VOSR 模型的说法与实际 v1.5.0 模型发布位置不一致。 |
| `README.md:125` | 冻结窗口存在短视频和 FFmpeg 输出兼容回退，不能一概理解为五窗口单进程完成。 |
| `README.md:167,181` | 给出的多脚本 `bash -n` 命令及门禁实现不能验证全部脚本。 |
| `README.md:183` | UI 测试的独立用户目录承诺未覆盖 AppKit 自动保存、工具发现迁移和全局剪贴板。 |
| `CLI/main.swift:459`、`C/Models.swift:342`、`M/WorkspaceInspector.swift:447` | CLI 帮助写 2–16 GB，Core 接受 1–64 GB，GUI 为 2–16 GB。需要明确三者的支持范围。 |

#### Windows 规划第 6 节

仅列与当前 Mac 实现不一致或缺少必要边界的条目。

| `docs/windows-v1/PLAN.md` | 应修正的规格 |
|---|---|
| `:218` 预检 | `C/MediaProcessor+Probe.swift:138–176` 使用 `abs(avg-nominal)/max(avg,nominal)>1%`。时间戳至少四个，间隔不超过 1 微秒直接判异常，容差为 `max(1ms,参考间隔×8%)`，分别检查中位间隔与标称间隔、各间隔与中位间隔。 |
| `:219` 分段 | `C/MediaProcessor+Video.swift:138–151,1035–1059` 的 8–600 帧约束用于规划，最后一段开放。8 帧保底可超过用户预算。 |
| `:222` Real-ESRGAN | `C/MediaProcessor+RealESRGAN.swift:24–33` 在物理内存不超过 8 GiB 时自动序列从 128 开始。手动 tile 只试指定值。视频缩放逻辑还位于 `C/MediaProcessor+Video.swift:549–557,594–615` 和 `C/MediaProcessor+Encoding.swift:299–308`，无补帧时可以在编码时缩放。 |
| `:224` 切镜 | `C/MediaProcessor+Video.swift:674–705,1119–1125` 先执行 RIFE 推理，再替换硬切处生成的过渡帧。 |
| `:225` 帧数核对 | `C/MediaProcessor+Video.swift:731–755,879–888` 未逐段核对编码后视频的实际帧数，主要核对 PNG 数和最终成品。最终验收允许 ±1 帧。 |
| `:227` 封装 | `C/MediaProcessor+Video.swift:962–1001` 仅当存在音轨、视频轨相对容器起点晚于 0.0005 秒时补偏移。来源元数据与章节的显式映射受开关控制。 |
| `:228` 时长与帧数 | `C/MediaProcessor+VideoAudit.swift:44–78,131–164` 视频时长容差为 `max(0.5s,2/max(1,fps))`。`max(0.35s,1%)` 属于音轨时长容差，音轨相对起点允许 0.25 秒。实际帧数只有明确报告时才比较，允许 ±1。 |
| `:228` 黑帧与冻结 | 同文件 `:114–129,216–226,283–299,329–378` 检测前 16 帧的交替黑帧模式。时长不超过 3 秒为一窗，不超过 12 秒通常为两窗，更长才五窗，另有去重。输出冻结达到 1.25 秒才对照原片，且需比原片多超过 0.75 秒。FFmpeg 7 的无标识输出会触发逐窗兼容路径。尺寸等仍使用独立 probe。 |
| `:229` 进度 | `C/MediaProcessor+ToolOutput.swift:47–57,109–118` 的 Real-ESRGAN 进度包含保存完成计数和当前图片百分比，完成事件还会突破约 1% 的合并阈值。RIFE 的转发代码位于 `C/MediaProcessor+Video.swift:928–955`。 |
| `:230` 剩余时间 | `M/AppModel+VideoEstimate.swift:8–33` 属于处理前的视频 AI 超分估时，最多使用前 500 个文件。不能直接作为所有阶段实时剩余时间的规格。 |
| `:231` 输出命名 | 视频后缀和编号的直接实现位于 `C/MediaProcessor+Video.swift:415–427`、`C/MediaProcessor.swift:360–371`。只引用 `Models.swift` 无法找到完整实现。 |
| `:232` 批量 | `C/MediaProcessor.swift:237–241` 保留全局错误中止机制。失败队列和按钮状态分别由 `M/AppModel+Processing.swift:213–225`、`M/AppModel.swift:292–299` 驱动，不能只引用 Core。 |

---

## 3. 上一轮未修复项复核

范围为 `docs/reviews/2026-11-12-core-concurrency-review.md` 的未修复清单。以下判断基于当前代码，未重复上一轮磁盘映像和真实媒体实验。

| 上轮 ID | 当前判断 | 证据、现实触发条件 | 本轮建议 |
|---|---|---|---|
| B5 | **仍存在** | `C/MediaProcessor+Image.swift:340–369` 每组最多四路。`C/FaithfulImageScheduling.swift:198–213,316–318` 允许两组独立执行。满足双目录并发条件且两组均有足够小图时可达到八路。总像素预算仍存在 | **修**。若规格要求全局四路，增加共享许可。否则修改规格并以资源测量说明上限 |
| RC4 | **仍存在** | `M/AppModel+Processing.swift:230` 等待结束清理。`M/AppModel+Recovery.swift:324–345,429–445` 清理期间 active session 仍存在，退出路径仍可能保存清理中的记录。需命中较短窗口 | **顺带修**。明确结束清理状态，退出等待已开始的清理事务。用可暂停的存储桩验证不会复活卡片 |
| I2 | **仍存在** | `C/GenerativeModelInstaller.swift:730–744,761–771` 看门狗忽略普通遍历错误，最终遍历仍会拒绝异常树。持续权限或 I/O 故障才会长期失去配额监控 | **修**。容忍短暂目录变化，对持续失败设界限并停止解压 |
| I3 | **仍存在** | 同文件 `:1042–1114,1335–1414` 首装失败会留下 `.vosr-coreml-failed-*`，现有恢复器不处理此类目录。`T/GenerativeModelInstallerSelfTests.swift:827` 明确保留隔离结果 | **低优先**。显示占用和可管理的清理入口。保留最近一次故障证据，禁止启动时无条件删除 |
| I4 | **仍存在** | 见 R1-05。Swift 与 Shell 都会在确认安装源前修剪 | **优先修** |
| I5 | **仍存在** | `C/GenerativeModelInstaller.swift:1450,1521–1547` 暂存验证已成功，备份目录同步失败触发回滚，却把新模型称为“失效新模型” | **顺带修**。区分内容校验失败、持久化失败以及回滚结果。无数据格式影响 |
| I6 | **仍存在** | 同文件 `:211,536–554,681–695,1335–1414` 正常路径依赖 `defer` 删除解压临时目录。恢复只扫描模型父目录。强退或崩溃可遗留较大解压目录 | **修**。登记本次拥有的解压路径及事务身份，后续锁内回收。不要扫描后直接删除所有同前缀目录 |
| I7 | **仍存在** | 同文件 `:749–752,780–802,989–999,1206–1218` 仍使用 `ditto -x -k`。文件大小与数据哈希未覆盖扩展属性、ACL 和资源分叉。最终实际保留哪些属性还取决于复制实现 | **修**。限制解压元数据并验证最终暂存树。同步更新 `S/model-install-lifecycle-test.swift:205` 对 ditto 参数的固定匹配 |
| V3 | **仍存在** | `C/MediaProcessor+Video.swift:731–755,879–888,1131–1136` 中间检查以文件计数为主。`C/MediaProcessor+VideoAudit.swift:72` 允许明确报告的编码帧数差一帧 | **修**。管线内部使用精确值，外部审计的估算期望值另设容差。构造少一帧的成品验证 |
| S5 | **仍存在** | `M/AppModel+VideoEstimate.swift:8–33` 按前 500 个文件运行 ffprobe。`M/JiGuangVisionMacApp.swift:111–118,159–163,188–204` 退出路径没有等待此扫描。慢文件系统或卡住的 ffprobe 更现实 | **修**。退出先取消估算任务，再等待对应进程及任务结束。使用阻塞 ffprobe 桩核对 PID |
| S6 | **仍存在** | `C/ProcessingRecovery.swift:1073–1085,1115–1124` 最终输出名追加后缀和编号，可能超过卷的文件名长度限制。仍是安全失败 | **低优先**。处理前按目标卷字节长度预检，必要时稳定截短主名称并保留后缀。不能改变正常文件名 |

### 理论项

| 理论项 | 当前判断 | 现实性与修复建议 |
|---|---|---|
| `.mappedIfSafe` 遇到 I/O 故障导致 SIGBUS | **仍存在，条件性**。`C/ProcessingRecovery.swift:291,517` | 需要确实发生映射且底层读取异常，不能仅凭静态代码断言必现。恢复日志通常适合普通读取或有界逐行读取，建议顺带消除映射依赖 |
| 基线 rename 成功后目录同步失败导致 `ownershipConflict` | **仍存在，值得提高优先级**。`C/DurableFileSystem.swift:186–216`、`C/ProcessingRecovery.swift:423–440`、`M/AppModel+Processing.swift:97–115` | 首次基线已改名，父目录同步报错，界面清空 active session。用户重试时生成新 UUID，磁盘上旧 UUID 触发所有权冲突。通过文件系统观察器只注入父目录同步失败即可覆盖。建议保留同一待确认任务身份，重新核对磁盘后再决定是否重试 |
| `fileExists` 把 EACCES 当不存在 | **情况变化，部分仍存在**。`C/ProcessingRecovery.swift:274,289,503,558,961` | 加载和部分日志路径仍有布尔检查。目标所有权读取 `:852–861`、工作目录清理 `:662–668` 已明确区分缺失和其他错误。建议继续收敛到明确的错误分类，重点修复可能触发新建或删除的路径 |
| rename 与写日志之间被强退产生 `-2` | **仍存在**。`C/ProcessingRecovery.swift:1089–1105` | 原子输出交换与恢复记录属于两个持久化动作。窗口很短，但显式强制终止可以命中。若必须保证严格一次交付，需要持久化提交意图和输出身份，再在恢复时核对。不能仅凭同名文件存在判成功。建议独立设计，不与普通错误处理混改 |

### #51、#53 修复的整体判断

上一轮的主要修复方向成立。当前静态证据最明确的新增边界为：

- C1 占名回退的非协作写入竞争，见 R1-06。
- B3 单张组绕过空间预检，见 R1-07。
- B4 回退目录准备没有故障隔离，见 R1-08。
- V2 音轨时长验收仍采用旧时间基准，见 R1-09。
- V1 仍保留 8 帧下限及开放尾段，见 R1-10。
- R1、RC5 在日志读取失败和接管目录合并上的交互，见 R1-13、R1-15。

没有发现足够证据将 R2 的并发检查点排空、V4 的真实 RIFE 完成计数以及 S3 的取消识别重新判定为未修复。

---

## 4. 测试隔离与前台问题

### 4.1 真实偏好文件遗留的根因

#### R1-27　中 · 自检每次创建新的持久偏好域

**位置**

- `T/SettingsAndMediaSelfTests.swift:45–53`
- `T/VideoEstimateSelfTests.swift:68–73`
- `C/AppSettingsStore.swift:14–48`
- `C/VideoUpscaleEstimate.swift:183–214`

用户已核实的遗留数量为 189 份设置测试 plist 和 138 份校准测试 plist，合计 327 份。

两处均使用每次随机生成的 `UserDefaults(suiteName:)`。这种 suite 是真实持久化域。`removePersistentDomain(forName:)` 清除域中的值，并不保证 cfprefsd 将底层文件移除。

UUID 解决了测试之间的键冲突，却使每次执行都创建一个新的持久化域。

**建议修复**

为设置存储和校准存储引入最小的键值存储接口，生产实现继续包装 `UserDefaults`，自检实现使用内存字典。

跨启动恢复测试由两个存储实例共享同一个内存后端，仍能覆盖编码、持久化逻辑、重新加载和重置。需要验证真实序列化时，可在测试专属临时目录中使用文件后端。

不建议继续创建随机 suite 后直接删除真实 Preferences 文件，也不建议清理历史 plist 作为本轮测试的一部分。

**回归诊断**

在独立临时测试账号中重复执行设置及校准自检，比较执行前后的测试专属偏好文件清单。断言新增文件为零，并保留现有跨实例读取和重置检查。

**置信度：高。**

#### R1-28　中 · AppKit 窗口保存和真实偏好域隔离不完整

**位置**

- `M/JiGuangVisionMacApp.swift:208–217`
- `M/AppModel.swift:165–201`
- `M/GeneralSettingsView.swift:4`
- `M/CompletionNotifier.swift:17–38`
- `S/ui-smoke-test.sh:145–164,514–539`
- `S/verify-app-runtime.sh:32–76`

应用主窗口使用 `Window(..., id: "main")`。用户已核实真实域中存在 `NSWindow Frame main` 和 `NSWindow Frame GoToSheet`。

UI 测试副本使用原始 bundle ID。即使应用自己的设置存储在测试模式下被关闭，AppKit 的窗口位置、原生选择面板及 SwiftUI 的 `@AppStorage` 仍有独立的偏好访问路径。

`HOME`、`CFFIXED_USER_HOME`、`CFPREFERENCES_AVOID_DAEMON` 可以作为隔离措施，但当前代码没有验证全部系统偏好写入都被重定向。

**建议修复**

1. 优先将常规 UI 状态验证改为无窗口诊断。
2. 后台界面验证使用独立测试用户，或专用测试 bundle ID 配合完整环境。
3. 需要使用原 bundle ID 的后台测试，按用户要求在启动前执行真实偏好域备份，结束后还原。
4. 收尾检查域内容、原本不存在的偏好文件、应用进程和系统注册状态。
5. 将偏好备份视为最后一道保护。测试期间不能依靠备份机制允许随意修改真实设置。

历史用户偏好不应因修复被重置。本轮没有读取或导出真实偏好域。

**回归诊断**

在一次性测试账号内，记录偏好域执行前状态，分别覆盖创建窗口、打开原生面板、取消、正常退出和异常退出。比较最终键值及新增文件。测试期间不得使用真实用户的窗口和目录。

**置信度：高，具体写入者及不同 macOS 版本表现需要隔离动态验证。**

---

### 4.2 测试和脚本隔离清单

| 入口 | 实际涉及的状态 | 审查结果及建议 |
|---|---|---|
| `jgv-selftest` 设置和估时测试 | 真实 `UserDefaults` suite | 已确认遗留，见 R1-27 |
| `T/DisplayFitSelfTests.swift:149`、`ComparisonSelfTests.swift:207,266`、`FaithfulGroupFailureSelfTests.swift:45,156`、`CoreConcurrencyReviewSelfTests.swift:218` | `ToolLocator.discover()` | 可能访问和迁移真实模型，见 R1-04 |
| `T/VideoChunkSelfTests.swift:214` | 分段夹具工具发现 | 同样需要注入测试工具根目录 |
| `T/GenerativeModelInstallerSelfTests.swift:209–218,239–245` | 直接以系统临时目录下的随机路径作为模型 destination | **新增隔离缺口**。锁和恢复扫描作用于 destination 的父目录，即整个该用户临时目录 |
| `T/ArchiveHardeningSelfTests.swift:458` | 测试符号链接指向 `NSHomeDirectory()` | 现有物理遍历应拒绝链接，未发现必须读取真实内容的理由。改为另一测试目录中的哨兵 |
| `T/UpdateSelfTests.swift:182–221` | 临时应用、签名与验证 | 未看到启动真实应用。仍应确保所有安装目标限定在临时目录 |
| `S/regression-test.sh:43–63,223` | 运行完整 selftest、CLI、读取打包工具 | 继承 suite 和工具发现问题。默认临时构建目录不能隔离两者 |
| `S/ci-media-smoke.sh:9–29,132–149,176–207,261` | 复制打包 CLI，使用资源夹具 | `JGV_RESOURCES_DIR` 只解决工具定位，不能保证用户模型隔离 |
| `S/regression-generative.sh:6,46–53` | 默认读取真实模型目录 | 应要求显式测试模型路径。即使指定路径，仍需修复发现器的真实目录回退 |
| `S/video-chunk-boundary-test.sh:9–33` | 临时媒体、默认 SwiftPM 构建和自检夹具 | 默认构建仍使用项目 `.build`。建议传显式隔离 scratch 和测试工具目录 |
| `S/system-stress-test.sh:8,32–40,84–168` | CLI、真实工具、默认 `dist/stress-report-*` 报告 | 工作目录和报告目录分离。将报告放到测试专属根目录，明确保留策略 |
| `S/verify-app-runtime.sh:32–76` | 直接启动主可执行文件，只设置 HOME、PATH、禁用更新 | **高风险入口**。没有真正实现独立启动探针，详见下文 |
| `S/verify-release-artifacts.sh:188–202` | 两次 CLI 检查及应用启动探针 | 同时继承工具迁移和启动隔离问题 |
| `S/build-app.sh:309–312` | CLI 检查和应用启动探针 | 同上。本轮未运行 |
| `S/ui-smoke-test.sh:514–539,722–735` | HOME、CFFIXED_USER_HOME、TMPDIR、UI root、LaunchServices | 对应用自身设置和恢复有部分隔离，仍涉及系统偏好、模型发现、剪贴板和前台 |
| `S/validate-project.sh:229–258` | GUI 驱动 typecheck，运行三个无界面测试脚本 | 这些 typecheck 本身不启动驱动。可作为后台验证基础，注意 scratch 与模块缓存 |
| `S/preview-compositing-test.sh`、`workspace-media-test.sh`、`workspace-recommendation-test.sh` | 视图像素、解码、推荐测试 | 未发现必须激活应用的流程。适合优先保留为后台回归 |
| `S/test-fast-photo-download.sh:5–55` | 临时函数和下载命令桩 | 结构上适合离线验证。保持桩环境完整，禁止失配时回退真实下载命令 |
| `S/package-generative-models.sh:7`、`install-generative-models.sh:383–406` | 默认真实用户模型路径 | 属于正式维护工具，不能直接当隔离测试执行 |
| `S/setup-macos.sh:333–346` | 构建、真实 `/Applications` 和用户 Applications 备份 | 属于正式安装流程，不能作为后台自检 |
| `S/update-signing.swift:26–49` 及签名、公证脚本 | 系统钥匙串和发布凭据 | 正式工具，测试应使用注入的临时测试密钥和命令桩 |

#### 自检安装器父目录范围问题

`C/GenerativeModelInstaller.swift:92–104,473–480,527–535,1393–1413` 在目标父目录创建 `.jgv-vosr-install.lock`，并扫描符合命名规则的 staging 和备份。

`C/DurableFileSystem.swift:512–520` 释放文件锁仅解锁和关闭描述符，没有删除锁文件。

因此 `T/GenerativeModelInstallerSelfTests.swift:211–212` 的现有目标选择会在共享临时父目录创建固定锁文件，并可能处理同父目录下符合安装器命名协议的其他目录。

应建立独占测试根，再在其下建立 `models/vosr-coreml`。用外层临时目录放置同名哨兵，断言整个测试结束后外层目录保持不变。

#### 运行时探针实际启动正常应用

`S/verify-app-runtime.sh:50–51` 传入 `--jgv-release-launch-probe`，但当前项目中没有找到对应的应用启动分支。

实际入口仍会创建主窗口、AppModel 和 UpdateController。禁用更新只能关闭更新流程，无法关闭工具发现、实例锁、设置加载和恢复记录读取。

此外，该探针主要判断进程约两秒内是否存活，以及有没有动态链接错误。若实例锁冲突导致模态提示，进程仍可能存活并被判成功。

**建议**增加独立的无窗口启动诊断路径，在创建 AppModel、实例所有权、通知器和 SwiftUI 窗口之前处理。通过明确的成功标志和退出状态验证运行时依赖，不再以存活时间作为主要判定。

#### `UserDefaults.standard`、通知及缓存

- `C/AppSettingsStore.swift:18–48` 默认使用 `.standard`，读取旧设置时还会迁移和删除旧键。
- `M/AppModel.swift:178–198` 在 UI root 存在时关闭应用设置和校准持久化，方向正确。
- `M/GeneralSettingsView.swift:4` 的 `@AppStorage` 没有使用上述设置存储。
- `M/CompletionNotifier.swift:17–38,47–69` 在 UI root 下不请求通知授权，不向通知中心添加通知。但更新 Dock 角标、`requestUserAttention` 发生在通知保护条件之前。
- `M/UpdateController.swift:26–50` 初始化时解析真实 Caches 路径。设置 UI root 或禁用更新后，不进入启动清理和检查流程。
- `M/WallpaperSetter.swift:27–30` 在 UI root 下使用测试 workspace，避免修改真实壁纸。
- 本轮检索没有发现项目脚本直接使用 `defaults write` 的路径。实际偏好污染仍可由 Foundation、SwiftUI 和 AppKit API 产生。

#### 临时文件保留策略

需要明确管理以下已有保留开关和目录：

- `JGV_KEEP_TEST_ARTIFACTS`
- `JGV_KEEP_STRESS_WORK`
- `JGV_UI_SMOKE_KEEP_FAILURE`
- `JGV_UI_SMOKE_EVIDENCE_DIR`
- `JGV_SWIFT_SCRATCH_PATH`
- 工作台驱动调用者提供的 root、截图、测试图片、PID 文件、模型副本和 `.trace`
- `dist/stress-report-*`
- 应用临时副本的 LaunchServices 注册

`S/ui-smoke-test.sh:37–52,125–138` 已尝试注销临时应用并删除测试根，注销失败仍可能遗留注册。应将清理失败作为测试结果的一部分报告。

---

### 4.3 UI 冒烟测试还会覆盖系统剪贴板

**R1-29　中 · 测试隔离与用户数据**

**位置** `S/ui-smoke-test.sh:437–452,486–487,1173–1200`、`M/AppModel+Diagnostics.swift:19–36`。

测试开始时读取通用剪贴板的所有可用数据，结束时通过 `defer` 清空并恢复最初快照。测试过程中还会清空通用剪贴板，检查复制诊断报告的结果。

如果用户在测试期间复制了新内容，测试结束时可能用旧快照覆盖这些内容。测试还会读取原有剪贴板中的敏感数据，即使它没有主动把数据写入报告。

**建议修复**

注入剪贴板接口。生产使用 `NSPasteboard.general`，测试使用专用命名剪贴板或内存实现，并测试复制结果、取消后不改写等业务行为。

回归时让模拟外部剪贴板在测试期间发生变化，断言测试不会读取或覆盖它。真实用户剪贴板保持不变。

**置信度：高。**

---

### 4.4 会抢前台的界面测试及后台化评估

下列脚本均未执行。

| 脚本 | 抢前台或输入操作 | 后台化建议 |
|---|---|---|
| `S/ui-smoke-test.sh:455–478,902,1116–1144` | PID 定向按键、焦点设置、激活 Finder 和应用、设置 AXFrontmost | 控件、任务状态、恢复、失败重试和进程退出大部分可无界面验证。Dock 与真实前台切换独立保留 |
| `S/accessibility-workspace-test.swift:66–97,150,168,200–216` | 激活应用、PID 定向按键、AX 焦点 | AX 名称、角色、值、启用状态可后台读取。键盘焦点与 VoiceOver 真实交互另测 |
| `S/capture-workspace.swift:31–69,174–177,274–275` | 激活应用、键盘事件、后续打开素材 | 以后台启动、诊断入口选中素材、按 PID 和窗口号截图代替。第 13 行还应要求全新 root |
| `S/generative-guidance-test.swift:72–89,121,156` | 主动激活和 AX 操作 | 容易后台化。将尺寸限制与提示条件做成纯状态测试，截图只读 |
| `S/model-install-lifecycle-test.swift:77–101,128,139–153,203–211` | 激活应用、原生文件面板的全局键盘事件、暂停实际 ditto 子进程 | 注入选择面板返回值和可暂停的安装执行器。保留独立的真实安装事务回归 |
| `S/preview-lifecycle-test.swift:81–89,113,154–159,184` | 激活、合成快捷键、打开素材 | 通过诊断入口启动预览和请求退出。进程等待、取消、删除目录均可后台验证 |
| `S/workspace-state-test.swift:61–68,97,126,232–236` | 激活应用、全局鼠标事件 | 尺寸、浏览位置、队列切换可以状态测试。拖动边界用直接调用布局计算及后台截图验证 |
| `S/workspace-longevity-test.swift:82–98,121,161–178,223` | 截图前激活应用，可选键盘导航，重新打开应用 | 500 项队列、内存、缓存及浏览状态可后台化。真实键盘延迟单独测 |

**容易遗漏的风险**

这里有多个驱动首次启动时设置了 `JGV_UI_SMOKE_TEST_ROOT`，后续调用 `NSWorkspace.shared.open` 或 `openApplication` 时却使用新的默认 `OpenConfiguration`。

如果原进程已经退出、崩溃或未被 LaunchServices 复用，第二次启动可能丢失隔离环境，并恢复正常更新逻辑。典型位置包括：

- `accessibility-workspace-test.swift:150`
- `generative-guidance-test.swift:156`
- `preview-lifecycle-test.swift:184`
- `workspace-state-test.swift:126`
- `workspace-longevity-test.swift:121,223`
- `capture-workspace.swift:176–177`

每次启动或打开文档都应使用同一隔离配置，并验证返回 PID 和测试身份。

#### 推荐的后台验证分层

| 检查 | 可行性 | 建议 |
|---|---|---|
| 队列、设置、恢复、失败重试、模型安装状态 | 高 | 无窗口 AppModel 诊断，注入文件、对话框、进程和偏好接口 |
| 布局、控件状态、可访问名称、提示文字 | 高 | 后台启动，按 PID 只读 AX，按窗口截图 |
| 缓存、内存压力、预览取消、完成事件 | 高 | 无界面夹具和可控任务 |
| AXPress、AXIncrement 等操作 | 中 | 可评估不调用 `activate` 的实现，但部分控件或弹窗仍会引起系统激活。必须监测前台身份 |
| 文件面板、确认框结果 | 高 | 测试替身返回确定的选择或取消，单独保留原生面板外观检查 |
| 实际 Command 快捷键、焦点链、鼠标拖拽、系统全屏与 Space 切换 | 低 | 需要独立测试桌面或专用用户会话 |
| 真实 VoiceOver 操作、Dock 抢注意、真实通知授权和系统壁纸 | 低 | 业务决策可无界面测试。系统集成验收放到专用会话 |

对于后续允许的后台副本，统一使用 `open -g -n` 或 `OpenConfiguration.activates = false`，显式传入隔离环境。每个阶段判断前台 PID 是否仍为用户原来的应用，发现变化即中止测试并清理。

本轮约束下，即使是 PID 定向的 CGEvent 也不能使用。

---

### 4.5 自动更新及发布链路补充结论

#### 下载、续传和校验

`C/UpdateDownloadPolicy.swift:4–27` 和 `M/UpdateController.swift:153–190` 的主要行为与 README 一致。

- 仅对明确列出的网络错误重试。
- 三次等待分别为 5、15、45 秒，最多四次尝试。
- 有 resume data 时优先续传。
- 正常下载接受 200，续传允许 200 或 206。
- 下载后的 ZIP 仍需经过长度和签名检查。

因此，错误的部分响应通常无法通过最终验签。当前没有发现足够证据认定任意半截 ZIP 可以正常安装。

仍有三个值得改进的边界：

1. 续传数据失效或服务器拒绝续传后，没有明确的一次性完整重下策略。
2. 清单的最低系统版本等展示和筛选字段没有与包内字段全面核对。
3. 安装前的最终内容复核和现场 build 检查存在 R1-01 的缺口。

#### `vision-e2e` 测试源可行性

**脚本目前有能力指向测试源，但不适合只改一个变量直接试发。**

在确认服务器目录映射成立的前提下，完整的测试配置应为：

| 项目 | 测试值 |
|---|---|
| `UPDATE_REMOTE_DIR` | `/var/www/updates/vision-e2e` |
| `UPDATE_FEED_URL` | `https://apps.jiguang.fun/updates/vision-e2e/update.json` |
| `UPDATE_SSH_TARGET` | 明确配置对应测试服务器或现有服务器的测试发布身份 |

这些是配置建议，未验证服务器路径，也没有连接服务器。

客户端 `M/UpdateController.swift:205–210` 支持通过进程参数域中的 `UpdateFeedURL` 覆盖清单地址，支持 HTTPS 及受限的本地 HTTP。

需要额外注意：

- 设置 `JGV_UI_SMOKE_TEST_ROOT` 会禁用更新。
- 设置 `JGV_DISABLE_UPDATES=1` 同样禁用更新。
- 单独覆盖 feed 并不隔离真实的更新缓存、实例锁和偏好。
- `C/UpdateInstaller.swift:147–154` 重启时只打开应用路径，未继承测试 feed 参数。新版重新启动后可能恢复正式更新源。

因此建议先完成独立更新测试配置，再在专用测试用户和一次性应用副本中验证完整升级及重启流程。

#### 旧 `update.json` 能否回滚

| 状态 | 回滚旧清单的实际效果 |
|---|---|
| 尚未检查更新的旧客户端 | 如果旧 ZIP 仍可用、清单完整且签名有效，可以继续看到旧版 |
| 已经下载并暂存问题版本的客户端 | 当前代码不会因为远程 build 降低而自动撤销 `readyUpdate` |
| 已经安装问题版本的客户端 | `manifest.build > currentBuild` 阻止正常降级 |
| 手中没有旧清单副本 | 当前发布脚本没有自动保留上一份 `update.json`，无法仅靠脚本回滚 |

正常抢修方式应当发布一个**更高 build 的修复版本**。恢复旧清单主要适用于阻止尚未接收问题版本的客户端继续获取它。

建议增加清单版本留存、服务端受控回滚，以及客户端明确的撤回机制。

#### 发布门禁的已有保护

`S/verify-release-artifacts.sh:81–92,111–138,188–202` 已检查唯一 ZIP 顶层、签名类型、嵌套 Mach-O、部分依赖，并比较松散应用与 ZIP 解压内容。该脚本提供的校验明显强于 `publish-update.sh` 自己的版本及签名检查。

建议让正式发布只消费通过上述门禁、带来源记录的不可变产物。先解决运行时探针的隔离问题，再将其作为正式发布依赖。

---

## 5. 待验证疑点

以下问题有代码依据，但仍依赖特定系统行为或动态输入。我没有将它们计算为已确认的运行时缺陷。

### Q-01　带旋转信息的手机视频可能在最终验收阶段被拒绝

**位置** `C/MediaProcessor+Probe.swift:22–32,83–95`、`C/MediaProcessor+Video.swift:184–207,453–458`、`C/MediaProcessor+Encoding.swift:288–308`、`C/MediaProcessor+VideoAudit.swift:44–51`。

探针读取的是编码宽高，没有看到相应的 display matrix 或旋转角度处理。抽帧没有显式关闭 FFmpeg 的自动旋转，验收仍使用原编码宽高。

**验证方法**

合成 1920×1080、90° 旋转元数据、无 HDR、恒定帧率的视频。分别测试补帧、超分、先超分再补帧，断言抽帧尺寸、预检目标尺寸、输出显示方向及验收一致。再覆盖 180°、270° 和无旋转。

**置信度：中。**

### Q-02　视频关闭元数据保留时，章节和音轨标签可能仍被 FFmpeg 自动映射

**位置** `C/MediaProcessor+Video.swift:775,984–1001`、`S/regression-test.sh:630–632`。

有音轨时，即使 `preserveMetadata == false`，仍会加入原始输入并映射音轨。关闭开关时只省略正向的 `-map_metadata 1` 和 `-map_chapters 1`，没有显式关闭自动映射。

**验证方法**

使用合成视频设置独立的容器标题、日期、章节、音轨标题和语言标记。分别打开和关闭保留选项，通过 ffprobe 比较输出 JSON 中的具体字段，同时检查全部音轨及编码仍正确。

**置信度：中。**

### Q-03　视频估算扫描在空闲退出后实际残留多久

S5 的取消等待缺口已经确认。真实 ffprobe 在父进程退出后是否立即因管道关闭结束，还取决于当时的工作阶段。

**验证方法**

使用独占的 ffprobe 桩，在输出前阻塞并记录 PID。触发估算后立即走模型退出诊断，检查正常退出、延迟退出、忽略 TERM 三种情况。只观察测试进程，不接触真实应用。

### Q-04　恢复路径在慢盘和文件提供器上的主线程阻塞程度

**位置** `M/AppModel+Recovery.swift:31–69`、`M/AppModel+Processing.swift:49–71`、`C/ProcessingRecovery.swift:820–849`。

两个恢复阶段都在 AppModel 隔离上下文内逐项执行 `open`、`fstat`、`pread`。数千个输入或远程文件的同步检查可累计成明显的主线程阻塞。`O_NONBLOCK` 也不能保证普通文件的所有存储操作立即返回。

**验证方法**

注入每项延迟 10–50 ms 的可读性检查器，建立 100、500、2000 项恢复夹具。测量主线程响应、取消延迟和每阶段耗时。不需要挂载用户真实网络盘。

若确认影响，建议将只读探测移到后台任务，提交前在主线程核对任务身份和配置版本。

### Q-05　生成式模型临时编译目录和同路径模型重新安装

**位置** `C/GenerativeImageProcessor.swift:180–209`、`M/AppModel+GenerativeModels.swift:38–55`。

`.mlpackage` 通过 `MLModel.compileModel(at:)` 返回临时编译路径，当前代码内未看到明确的后续清理。已加载模型缓存也只按目录 URL 判断是否复用。

**验证方法**

在测试专属临时目录中记录加载 `.mlpackage` 前后的编译目录。测试重复加载、应用退出、同路径重新安装和重新推理。确认系统是否自动管理临时产物，以及已加载实例何时刷新。

当前正式安装包的固定哈希限制了同路径不同有效模型的现实场景，因此暂不建议优先调整缓存逻辑。

### Q-06　管理员安装路径的跨卷失败与残留恢复

R1-02 的非原子操作已经由代码确认。不同 macOS 版本和卷类型对 `mv` 中途失败后目标目录的保留方式仍需实测。

**验证方法**

使用两份独立测试卷和非提权安装事务夹具，注入复制空间不足、故障中断和目标目录已存在。记录新旧应用的内容摘要、正式路径是否存在及恢复后的目录结构。

### Q-07　RC1 强制放弃时缺失卷路径仍参与实际清理

**位置** `C/ProcessingRecovery.swift:724–752`。

`discardingUnmountedVolumes == true` 只跳过挂载检查，实际传给 `cleanupWorkDirectories` 的仍是完整 scopes。正常情况下不存在路径会被安全忽略，但原挂载点存在同名本地目录或异常残留时，行为值得核实。

**验证方法**

使用注入的卷列表和受控临时目录模拟失联卷根，分别验证缺失、权限错误和同名占位路径。确认二次放弃只清理仍可确认归属且处于已挂载范围内的工作目录。

---

## 6. 建议批次划分

建议以**文件所有权互斥**划分修复批次。同一个源文件只归一批修改，其他批通过已有接口、新增独立文件或明确依赖使用其结果。

### 6.1 批次与文件归属

| 批次 | 建议内容 | 主要文件归属 | 依赖 |
|---|---|---|---|
| A1　测试存储与工具发现 | R1-04、27，临时安装器父目录、真实路径回退 | `C/ToolLocator.swift`、`AppSettingsStore.swift`、`VideoUpscaleEstimate.swift`，`T/SettingsAndMediaSelfTests.swift`、`VideoEstimateSelfTests.swift`、`GenerativeModelInstallerSelfTests.swift`，新增测试环境及内存存储文件 | 无，首先完成 |
| A2　后台验证和测试脚本 | R1-28、29，启动探针、焦点、剪贴板、测试目录、通知与 AppKit 隔离 | `M/JiGuangVisionMacApp.swift`、`CompletionNotifier.swift`、`GeneralSettingsView.swift`、`AppModel+Diagnostics.swift`，`S/verify-app-runtime.sh`、`ui-smoke-test.sh`、各 UI 驱动、媒体回归和压力脚本 | A1 的隔离接口 |
| B　输出与恢复存储 | R1-06、13–15，RC1 清理、S6、四个理论项中的存储问题 | `C/ProcessingRecovery.swift`、`DurableFileSystem.swift`，`T/RecoverySelfTests.swift`、`RecoveryBaselineCacheSelfTests.swift`、`DurabilitySelfTests.swift`，新增恢复事务测试 | A1 后验证 |
| C　应用队列与恢复状态 | R1-16–19、21、26，RC4、S5、恢复主线程阻塞 | `M/AppModel.swift`、`AppModel+Inputs.swift`、`AppModel+Processing.swift`、`AppModel+Recovery.swift`、`AppModel+PhotoFidelity.swift`、`AppModel+VideoEstimate.swift`、`ContentView.swift`、`WorkspaceInspector.swift`，`C/Models.swift` | A1、B。与 A2 约定退出等待接口 |
| D　忠实图片调度与资源预算 | R1-07、08，B5，并行目录报告及物理提交顺序 | `C/MediaProcessor.swift`、`FaithfulImageScheduling.swift`、`MediaProcessor+Image.swift`、`MediaProcessor+RealESRGAN.swift`，`T/FaithfulGroupFailureSelfTests.swift`、`RealESRGANRetrySelfTests.swift` | A1。复用 B 的提交接口 |
| E　视频、CLI 和媒体验收 | R1-09–12、V3、Q-01、Q-02 | `C/MediaProcessor+Video.swift`、`MediaProcessor+Probe.swift`、`MediaProcessor+VideoAudit.swift`、`MediaProcessor+Encoding.swift`、`CLI/main.swift`，`T/VideoChunkSelfTests.swift`、`MediaSelfTests.swift`、`CoreConcurrencyReviewSelfTests.swift` | A1。图片元数据先在 CLI 明确限制支持范围，避免与 D 共同修改图片处理文件 |
| F　模型安装及解压恢复 | R1-05、24、I2–I7，Q-05 | `C/GenerativeModelInstaller.swift`、`GenerativeImageProcessor.swift`、`M/AppModel+GenerativeModels.swift`、`S/install-generative-models.sh`、`T/ArchiveHardeningSelfTests.swift`，新增独立安装回归文件 | A1。若更改 ditto 参数，A2 的驱动应先解除固定参数匹配 |
| G　自动更新事务 | R1-01、02，续传回退、最低系统版本核对、ready 状态 | `C/UpdateManifest.swift`、`UpdateInstaller.swift`、`UpdateDownloadPolicy.swift`、`M/UpdateController.swift`、`T/UpdateSelfTests.swift` | A1、A2。独立于生产发布 |
| H　生产发布与产物门禁 | R1-03、22、23、25，测试源、清单留存和回滚 | `S/release-version.sh`、`build-app.sh`、`verify-release-artifacts.sh`、`validate-project.sh`、`publish-update.sh`，新增离线发布桩测试 | A2，正式端到端验证依赖 G |
| I　结果显示与壁纸一致性 | R1-20 | `C/ComparisonImagePipeline.swift`、`M/WorkspaceMediaLoader.swift`、`WallpaperSetter.swift`、`T/ComparisonSelfTests.swift` | A1 |
| J　规格及 Windows 规划 | 汇总本文文档差异，记录最终行为 | `PRODUCT_STATUS.md`、`README.md`、`CHANGELOG.md` 的 Unreleased 段、`docs/windows-v1/PLAN.md` | 相关实现批次完成后统一更新 |

A1 持有 `VideoUpscaleEstimate.swift`，应顺带为该文件的异常数值转换提供安全处理。E 批对其行为做接口级验证即可。其他跨批共享的 selftest 注册入口建议由 A1 预先提供统一注册方式，避免多个批次争用 `T/main.swift`。

### 6.2 推荐执行顺序

```text
A1 测试隔离基础
 ├─ A2 后台验证
 ├─ B  恢复存储
 ├─ D  图片调度
 ├─ E  视频验收
 ├─ F  模型安装
 └─ I  对比缓存

B + A2 → C 应用队列与恢复状态
A2     → G 自动更新事务
A2 + G → H 发布链路
各行为稳定后 → J 文档统一校准
```

代码修改可以按照文件归属并行安排。实际验证建议遵循以下资源限制。

| 验证类型 | 批次 | 并行安排 |
|---|---|---|
| 纯参数、编码解码、状态机和命令桩测试 | A1、B、C、E、G、H、I | 使用独立 scratch、临时根和测试身份后可有限并行 |
| 严格 Swift 构建及完整 selftest | 所有批次 | 建议按批串行，避免共享 SwiftPM 缓存和资源竞争 |
| exFAT/FAT32/APFS 磁盘映像和容量故障注入 | B、D、E、G | **串行**，不得与其他磁盘压力测试同时执行 |
| Real-ESRGAN 图片、大批量、显存失败重试 | D | **GPU 串行** |
| RIFE、视频增强、硬件编码、长视频 | E | **GPU 与编码器串行** |
| VOSR Core ML、实际模型包安装、解压强退 | F | **串行**，避免与其他 GPU 和磁盘密集测试混跑 |
| 后台测试应用、窗口偏好和更新重启 | A2、G | **专用会话串行**，不能与其他应用副本测试共享偏好域 |
| 真实前台快捷键、拖拽、系统面板、VoiceOver | A2 | 仅专用测试桌面。当前公共约束下不能执行 |
| 测试源端到端及正式发布 | H | 单独运行，另行明确发布授权。本轮不涉及实际发布 |

后续所有构建和测试命令统一使用 `nice -n 10`，并将隔离检查作为运行前置条件。

**建议最先安排 A1、A2、B、G 四批。** 这样可以先建立可信的本机合并门禁，同时处理数据和升级安全风险。D、E、F 的真实媒体实验放在隔离完成之后。

---

## 7. 实际运行的命令

以下为本轮实际进行的只读检查。重复的文件片段读取和检索按命令形式合并列出。

### 7.1 工作目录、版本与提交范围

```sh
pwd
git --no-pager log -5 --oneline

ls /opt/homebrew/bin/git /Applications/Xcode.app/Contents/Developer/usr/bin/git /Library/Developer/CommandLineTools/usr/bin/git

/Library/Developer/CommandLineTools/usr/bin/git --no-pager log --oneline 41d233e^..225c098
/Library/Developer/CommandLineTools/usr/bin/git --no-pager diff --stat 41d233e^ 225c098
/Library/Developer/CommandLineTools/usr/bin/git --no-pager log -1 --format='%h %D' 071dcae
/Library/Developer/CommandLineTools/usr/bin/git rev-list --count HEAD
/Library/Developer/CommandLineTools/usr/bin/git tag --merged HEAD --list 'v*' --sort=-version:refname | head -10
```

`41d233e^` 用于包含首个修复提交本身。

**需要披露的工具行为**：首次普通 `git log` 触发了 Apple 系统 Git 启动器的开发工具路径探测，日志中出现 `xcrun`、`xcodebuild` 及 `/tmp/xcrun_db-*` 缓存写入尝试。只读沙箱拒绝了该缓存写入。此后改为直接调用 Command Line Tools 中的 Git 二进制。我没有发起项目构建，也没有尝试解除沙箱限制。

### 7.2 文件清点及文档

```sh
rg --files Sources scripts | sort
rg --files Sources/jgv-selftest scripts | sort
wc -l Sources/*/*.swift scripts/*sh

cat PRODUCT_STATUS.md
cat -n README.md
rg -n '^#' README.md
head -25 CHANGELOG.md
cat docs/reviews/2026-11-12-core-concurrency-review.md
sed -n '/^## 6[. 、]/,/^## 7/p' docs/windows-v1/PLAN.md
sed -n '87,91p' README.md
rg -n '保留|内存|tmp|多路|兼容' BENCHMARKS.md MODEL_EVALUATION.md | head -20

cat /Users/jiguang/Projects/jiguang-vision-mac/docs/swiftui-audit/README.md
```

最后一条只从当前 worktree 读取用户指定的审计文档，没有进入主检出执行命令。

### 7.3 源码和脚本定位

重复使用的只读命令为 `rg -n`、`cat -n`、`sed -n`、`sed -E`、`head`、`tail`、`cut` 和 `sort`，按行号检查当前报告列出的源码和脚本。

实际检索内容包括以下命令形式：

```sh
rg -n 'UserDefaults|AppStorage|\.standard\b|defaults (write|delete|read|export|import)|CFFIXED|HOME\b' Sources scripts

rg -n 'activate\(|CGEvent\(|activates =|\.post\(|postToPid|kAXFrontmostAttribute|\.environment =|openApplication\(' scripts/*swift scripts/ui-smoke-test.sh

rg -n 'discover\(|\.standard\b|suiteName:|homeDirectoryForCurrentUser|NSHomeDirectory|\.userDomainMask|defaultDestinationURL' Sources/jgv-selftest scripts

rg -n 'preserveMetadata|strip-metadata|保留.*元数据|删除.*元数据|移除.*元数据|\.mlpackage' Sources README.md PRODUCT_STATUS.md scripts/regression-test.sh

rg -n 'availableSpace\(|[Ii]nsufficientSpace|[Ff]aithfulImageGroupRequiredBytes' Sources/JiGuangVisionCore

rg -n 'destinationLockName|stage-|failed-|recoverInterruptedAtomic|acquireDestinationLock|func install\(' Sources/JiGuangVisionCore/GenerativeModelInstaller.swift

cat -n Sources/JiGuangVisionCore/ProcessingRecovery.swift
cat -n Sources/JiGuangVisionCore/MediaProcessor+Video.swift
cat -n Sources/JiGuangVisionCore/MediaProcessor+Image.swift
cat -n Sources/JiGuangVisionCore/GenerativeModelInstaller.swift
cat -n Sources/JiGuangVisionCore/UpdateInstaller.swift
cat -n Sources/JiGuangVisionMac/AppModel+Recovery.swift
cat -n Sources/JiGuangVisionMac/AppModel+Processing.swift
cat -n Sources/JiGuangVisionMac/UpdateController.swift
cat -n Sources/jgv-cli/main.swift
cat -n scripts/publish-update.sh
```

其他同类检索包括处理进程、取消、检查点、帧数、模型安装、恢复、提交、偏好、媒体缓存、显示器、壁纸、发布校验和测试夹具。部分命令通过 `sed -n` 限定行段，通过 `sed -E` 压缩显示空白。

本节对同类命令做了归并，未逐字重复每一次不同的 `rg` 正则和 `sed` 行段。

---

## 8. 未覆盖范围与剩余风险

1. **没有动态验证。** 本轮没有执行 SwiftPM、selftest、任何项目脚本、CLI、FFmpeg、Core ML 或应用。所有动态效果都需要后续隔离回归确认，未声称已经复现。
2. **没有读取真实资料库和偏好。** 327 份空 plist、真实窗口偏好及 VOSR 资产所在 Release 使用用户已核实的事实。
3. **没有访问更新服务器、GitHub 或测试源。** 尚无法确认远程目录映射、HTTP Range 支持、服务器缓存策略、旧清单备份是否另有运维机制，以及当前 Latest Release 的实时状态。
4. **没有验证真实文件系统故障。** 非排他提交竞争、父目录同步失败、网络卷异常和跨卷管理员安装需要受控的文件系统夹具。
5. **没有查看私人样片。** 视频旋转、章节、音轨时长和元数据验证建议全部从合成媒体开始。
6. **没有真实 GPU 或性能测量。** 当前主要资源发现来自静态预算、任务上限、缓存键和同步 I/O。没有充分证据报告其他持续性内存泄漏、句柄泄漏或一般性进程残留。
7. **没有重复审计 SwiftUI 风格。** 已结合上一轮 SwiftUI 审计待办，只报告影响队列、恢复、显示器适配、结果显示与测试隔离的正确性问题。
8. **没有对全部第三方二进制进行内部实现审计。** 本轮覆盖应用如何调用、取消、监测和验收这些工具，未检查其内部算法。

综合来看，当前最有价值的下一步是先修复测试隔离和更新事务，再用确定性的故障注入补齐 #51、#53 的边界。这样后续每一批的修复结论都能由本机回归独立核实，并避免验证过程本身继续改动用户环境。