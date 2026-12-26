# JiGuang Vision macOS 图标研究与重设计交付报告

## 1. 研究核心结论与文档路径

- 完整研究与设计文档：`/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-research.md`
- 核心研究结论：
  - 遵循 Apple HIG 与 WWDC25（Session 220 / 361）规范：单一核心概念、强轮廓优先、1024×1024 方形未遮罩画布、同心圆角安全区、2–4 组干净填充矢量层，将折射/半透明/高光/投影交由 Apple Icon Composer 与系统 Liquid Glass 实时计算，严禁预烘焙霓虹发光或玻璃特效。
  - 国际大厂与专业影像软件（Final Cut Pro、Compressor、Motion、Preview、Photos、Pixelmator Pro、DaVinci Resolve、Topaz 系列、Upscayl）共性规律在于把核心功能动作具象化为一个稳定识别的主结构（如 Compressor 对应「压缩」，Final Cut Pro 对应「剪接」），避免抽象 AI 发光体或廉价渐变。
  - 工程打包采用双轨兼容方案：macOS 26/27 通过 `CFBundleIconName = AppIcon` + `actool` 编译 `AppIcon.icon` 生成的 `Contents/Resources/Assets.car` 原生支持 Liquid Glass（Default / Dark / Clear / Tinted）；macOS 13–15 通过 `CFBundleIconFile = AppIcon.icns` + 规范留白的 1024 px 透明 PNG 生成完整 10 档（16–1024 px）`AppIcon.icns`。

## 2. 最终核心隐喻、配色方案、功能关联与淘汰记录

- **唯一核心隐喻：「阶跃超清画帧」（Escalating Cinema Frame Cascade）**
  - 沿 45° 光学轴由左下至右上等比阶跃放大的三层宽画幅（约 1.28:1）影像帧序列：柔和退后的源帧 → 半透明 Liquid Glass 补帧过渡层 → 前景放大、边缘如刀锋般锐利的纯白高清主画帧（内嵌由深石墨暗面与纯白受光面构成的高反差雕塑山脊）。
- **与 JiGuang Vision 核心功能的直接映射**：
  - **图片超分 / 视频超分 / 细节恢复**：三帧线性放大 `1.0× → 1.31× → 1.64×`（面积跃升约 2.69 倍），清晰度由柔和低反差递增到刀锋级黑白光影脊线，直观呈现放大与细节还原。
  - **RIFE 视频补帧 / 先超分再补帧**：三帧等距连续推进，中间层启用真实半透明 Liquid Glass 材质，直接表达原始帧与高清目标帧之间的连续补帧过渡。
- **克制配色体系（1 主品牌色 + 白 + 深石墨）**：
  - 唯一主品牌色：Polar Slate-Teal 极光深青岩 `#124E5A`（深色模式自动切换 Obsidian Polar Slate `#0E2028`），在 Dock 中与系统蓝（Finder/Safari/Xcode）及亮紫（Upscayl）清晰区隔，同时低调延续「极光」品牌血统，零霓虹与零 AI 味。
  - 中性色：Optical White 光学纯白 `#F9FBFC` / `#FFFFFF` + Deep Studio Graphite 深石墨 `#16232D`（同色系 Glacier Tint `#CAE4EB` / `#BCD8E0` 仅用于玻璃过渡层与次峰反光面）。
- **被主动放弃的方向与理由**：
  1. 全部历史遗留方案（玻璃球光带、霓虹棱镜、青蓝紫多色渐变、泛化分屏画框、单独放大镜、像素网格）：存在明显 AI 生成感或与预览/搜索/分屏/马赛克功能错位。
  2. 圆形镜头/光圈内景：强绑定相机拍摄工具，且在 Liquid Glass 下易误读为玻璃球。
  3. 四角取景裁切框：强绑定截图/录屏/扫码工具。
  4. 细密胶片齿孔长条：16 px / 32 px 下齿孔糊成边缘噪点，且偏向播放器/剪辑软件。
  5. 等大叠放照片卡片 + 太阳小山：属于通用相册/图片占位符符号，无法表达超分放大与锐度恢复。

## 3. 新增与修改文件清单

- **研究与交付文档**
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-research.md`
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-report.md`
- **Adobe Illustrator 与分层 SVG 源文件**
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.ai`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon-layered.svg`
- **Apple Icon Composer `.icon` 源文件**
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/icon.json`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/01-source-frame.svg`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/02-interpolated-frame.svg`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/03-master-bezel.svg`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/04-master-sky.svg`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/05-master-ridge-shadow.svg`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/06-master-ridge-secondary.svg`
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icon/Assets/07-master-ridge-light.svg`
- **PNG / ICNS 兼容资源与多尺寸导出**
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.png`（1024×1024 RGBA，macOS 824/1024 光学网格留白）
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/AppIcon.icns`（完整 10 档 16–1024 px）
  - `/Users/jiguang/Projects/jiguang-vision-mac/Resources/Brand/exports/AppIcon-{16,32,64,128,256,512,1024}.png`
- **视觉验证截图与实机解析图**
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/01-appearances-sheet.png`（Default / Dark / ClearLight / ClearDark / TintedLight / TintedDark）
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/02-small-sizes-sheet.png`（16 / 32 / 64 / 128 px 浅深底实测与放大）
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/03-icon-composer-gui.png`（Apple Icon Composer 实机窗口）
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/04-finder-dist.png`（Finder 128 px 图标视图、右侧大预览与底部 16 px 路径栏）
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/05-dock-real.png`（macOS 真实 Dock 与系统/专业应用同屏）
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/iconcomposer-{Default,Dark,ClearLight,ClearDark,TintedLight,TintedDark}-512.png`
  - `/Users/jiguang/Projects/jiguang-vision-mac/docs/icon-redesign-verification/nsworkspace-{16,32,64,128,256,512}.png`
- **打包配置与脚本**
  - `/Users/jiguang/Projects/jiguang-vision-mac/packaging/Info.plist`
  - `/Users/jiguang/Projects/jiguang-vision-mac/scripts/build-app.sh`
- **构建产物**
  - `/Users/jiguang/Projects/jiguang-vision-mac/dist/JiGuang Vision.app`
  - `/Users/jiguang/Projects/jiguang-vision-mac/dist/JiGuang-Vision.zip`

## 4. 全项验证结果汇总

- **Adobe Illustrator 矢量分层**：在 Adobe Illustrator 2027（31.0.1）中建成 1024×1024 规范分层 `.ai` 与分层 `.svg`，7 个前景矢量层均为闭合纯填充路径（零 `<clipPath>`、零烘焙阴影/发光/描边），光学中心 `(512, 512)` 精确对齐。
- **Icon Composer 四类外观（经 v1–v4 四轮视觉迭代定稿）**：`Default`、`Dark`、`ClearLight`、`ClearDark`、`TintedLight`、`TintedDark` 全部层次清晰、无透底干扰、景深明确，且已在 Apple Icon Composer.app 实机界面复核通过。
- **16 px / 32 px / 64 px 小尺寸验证**：在浅色与深色背景下实测 1:1 与像素放大均保持三阶放大轮廓与黑白山脊清晰可读，无发糊或糊团。
- **Finder 与 Dock 实机验证**：真实加载 `dist/JiGuang Vision.app`，Finder 图标视图、右侧检查器预览、底部 16 px 路径栏以及实时 macOS Dock 中均以原生 Liquid Glass 尺寸与质感呈现，与 Xcode / Illustrator / Icon Composer 等并排比例完全一致，无套框缩放问题。
- **`dist/JiGuang Vision.app` 与 `dist/JiGuang-Vision.zip` 校验**：
  - `Info.plist`：`CFBundleIconFile = AppIcon.icns`、`CFBundleIconName = AppIcon`，`plutil -lint` 通过；
  - `Contents/Resources/Assets.car`（1.6 MB）：`xcrun assetutil --info` 确认含 `AppIcon` 16–1024 px、`IconGroup`、`Vector`、`NSAppearanceNameDarkAqua`；
  - `Contents/Resources/AppIcon.icns`（717 KB）：`iconutil -c iconset` 确认完整含 10 档（`16x16` 至 `512x512@2x`）；
  - `Contents/Resources/AppIcon.png`（1024×1024，`hasAlpha: yes`）；
  - `NSWorkspace.shared.icon(forFile:)` 实测解析为全新 Liquid Glass 图标；
  - `scripts/verify-release-artifacts.sh "dist/JiGuang Vision.app" "dist/JiGuang-Vision.zip"` 全部通过（版本 1.6.3 构建 179、ZIP 安全路径、松散应用与 ZIP 解压内容一致、ad-hoc 签名、99 个动态库与嵌套 Mach-O、隔离 PATH、无界面启动探针 `JGV_RELEASE_LAUNCH_PROBE_OK`）。
  - 备注：未向远程推送，也未修改任何 GitHub PR/Issue。
