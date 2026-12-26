# JiGuang Vision macOS 应用图标深度研究与重设计方案

> 面向产品：**JiGuang Vision**（原生 macOS 本地 Apple Silicon AI 影像增强工作室：图片超分、视频超分、RIFE 视频补帧、先超分再补帧）
> 目标环境：原生适配 macOS 26 / 27 Liquid Glass（Icon Composer `.icon` → `Assets.car` + `CFBundleIconName`），同时完整兼容 macOS 13–15（1024 px 透明通道 PNG + 全尺寸 `.icns`）。

---

## 一、项目现状盘点与历史方案诊断

在开始新一轮设计前，先对项目内既有的视觉与打包资产做了完整盘点：

| 历史位置 | 视觉方案 | 诊断结论 | 处理方式 |
| --- | --- | --- | --- |
| `HEAD:Resources/Brand/AppIcon.png` | 深蓝底 + 发光玻璃球 + 霓虹青绿蓝紫光带 + 像素尾巴 | 典型 AI 生成感堆叠（玻璃球、霓虹渐变、发光、像素碎片），与原生 macOS 专业工具割裂 | 彻底淘汰 |
| `docs/icon-variants/01–05` | 极光棱镜、波浪分屏、发光透镜、晶体五边形、霓虹 J 字标 | 全部存在青蓝紫多色霓虹渐变、自绘高光与发光光斑 | 彻底淘汰 |
| `docs/icon-variants/apple-simple-set` | 石墨分屏、钴蓝透镜、橄榄叠图、珊瑚光圈、靛蓝 J | 分别落入泛化分屏、相册叠图、相机光圈或无语义字母标 | 彻底淘汰 |
| `docs/icon-variants/apple-composer` / `AppIcon.icon.split-frame` | 蓝底白框左右分屏画框 | 过度泛化，小尺寸读起来像窗口分屏/布局切换按钮，无法体现影像超分与视频补帧 | 彻底淘汰 |
| `docs/icon-variants/resolution-grid` | 蓝底黑框内 2×2 → 4×4 像素方块网格 | 属于像素网格套路，视觉上偏向马赛克/拼图/图标网格工具 | 彻底淘汰 |
| 工作区当前 `Resources/Brand/AppIcon.icon` & `AppIcon.png` | 蓝底白色放大镜 + 嵌套小圆角方块 | 单独放大镜隐喻与系统自带 Preview/搜索撞车，偏向「查看/搜索」而非「超分与补帧增强」 | 彻底淘汰 |

### 既有工程与打包约束

检查 `packaging/Info.plist`、`scripts/build-app.sh`、`scripts/generate-app-icon.sh`、`scripts/validate-project.sh` 与 `scripts/verify-release-artifacts.sh` 后，确认以下既有工程契约必须保持向后兼容：

1. `Resources/Brand/AppIcon.png` 必须是 `1024 × 1024` 且包含透明通道（`hasAlpha: yes`），同时打包进 `Contents/Resources/AppIcon.png` 与编译出 10 档全尺寸 `Contents/Resources/AppIcon.icns`。
2. `packaging/Info.plist` 保持 `CFBundleIconFile = AppIcon.icns`（满足 macOS 13–15 与既有校验脚本），并新增 `CFBundleIconName = AppIcon` 配合 `actool` 编译生成的 `Contents/Resources/Assets.car`，让 macOS 26 / 27 直接读取原生多层 Liquid Glass 动态图标。
3. 实测本机 Xcode `actool`（v27.3）在直接编译 `.icon` 时必须传 `--output-partial-info-plist` 才会同时产出 `Assets.car` 与回退 `.icns`，但 `actool` 自动产出的兼容 `.icns` 仅包含 16/32/128/256 四档；因此打包流程采用**双轨互补**：`actool` 产出原生 `Assets.car`，`generate-app-icon.sh` 用光学留白规范后的 1024 px 透明 PNG 生成完整 10 档（16–1024 px）`AppIcon.icns`。

---

## 二、Apple HIG、WWDC25 与 Icon Composer 规范提炼

综合 Apple Human Interface Guidelines（App Icons）、WWDC25 Session 220《Say hello to the new look of app icons》、WWDC25 Session 361《Create icons with Icon Composer》以及本机 Xcode 27.3 / Icon Composer 实测结果，提炼出六项硬性执行标准：

1. **单一核心概念 + 强轮廓优先**：图标必须在 0.2 秒内靠整体轮廓（silhouette）被识别，而不是靠内部细线、纹理或文字。16 px 与 32 px 下仍须保持清晰辨识。
2. **统一 1024 × 1024 方形未遮罩画布与同心圆角网格**：矢量源图层在 1024 × 1024 方形画布中绘制，**绝不预切外部圆角**，由 macOS 与 Icon Composer 统一应用超椭圆（squircle）遮罩。主体元素应落在中心光学安全区（约 `128…896`，即 768 × 768 内区），内部圆角与外部超椭圆保持同心和谐比例。
3. **2–4 个干净填充矢量层，严禁预烘焙特效**：Adobe Illustrator 中输出**平涂、实色、路径简洁、无自绘阴影/模糊/发光/倒角**的分层 SVG；所有材质折射、半透明、顶部方向高光（specular）与层间投影（shadow）交由 Icon Composer 与系统实时计算。
4. **背景克制安静**：背景采用单一稳定品牌色的纯色或系统 `automatic-gradient`，承担托底与品牌辨识作用，不放多余纹理、光斑或渐变彩虹。
5. **四类系统外观全覆盖（Default / Dark / Clear / Tinted）**：
   - **Default（浅色）**：品牌主色底板 + 清晰明度层级；
   - **Dark（深色）**：通过 `fill-specializations`（`appearance: "dark"`）切换至深邃暗色底板，避免在暗色 Dock 中刺眼或对比度塌陷；
   - **Clear（ClearLight / ClearDark）**：依靠真实的 Z 轴图层分组、玻璃折射（`glass: true`）、边缘高光（`specular`）和层间阴影形成立体雕塑感，不依赖颜色区分层次；
   - **Tinted（TintedLight / TintedDark）**：依靠干净的明度阶梯（深色画面底、半透中间层、高明度白色主框架与受光面）保证单色着色后仍一眼可读。
6. **多尺寸实机验证**：必须在 16 px、32 px、64 px 实际像素尺寸以及 Finder / Dock 真实打包 `.app` 环境下逐一检查，任何发糊、糊团或轮廓不清立即回 Illustrator 与 Icon Composer 修正。

---

## 三、国际大厂与专业影像 / 视频软件图标隐喻拆解

| 软件 | 核心物体 / 隐喻 | 配色策略 | 值得借鉴之处 | 需警惕的陷阱 |
| --- | --- | --- | --- | --- |
| **Final Cut Pro** | 电影场记板（Clapperboard） | 深石墨主体 + 标志性色条 | 极强的行业物体隐喻，一秒绑定专业影视剪辑；轮廓极稳 | 不宜照搬多色条，避免偏离极光克制单主色定位 |
| **Compressor** | 工业压机 / 编码机械装置 | 深蓝灰 / 金属石墨 | 直接把「压缩转码」的动作转化为物理力学隐喻（挤压），与主剪辑软件明确区隔 | 机械零件细节过多时在 16 px 易碎，现代 Liquid Glass 下需简化块面 |
| **Motion** | 动力学旋涡 / 轨迹 | 品牌深蓝 + 纯净光感层次 | 用空间层叠表达时间与运动感 | 过于抽象的线条在缺少具体载体时容易显得像通用特效 |
| **Preview** | 照片 + 放大镜 | 柔和蓝灰底 + 写实照片与镜片 | 语义极直白（查看/审阅图片文档） | 放大镜已被系统「预览」与「搜索」强占，用于影像增强会造成功能错位 |
| **Photos** | 叠层半透明花瓣色轮 | 白底 + 半透明叠色 | 充分利用系统半透明叠加制造层次感 | 多彩花瓣属于消费级图库记忆，不符合专业本地增强工作室气质 |
| **Pixelmator Pro** | 画笔笔触 / 调色创作形态 | 浓郁紫蓝艺术色 | 现代 macOS 原生质感强，比例饱满圆润 | 偏重「绘画创作」，与超分恢复和补帧处理语义不同 |
| **DaVinci Resolve** | 光学三色棱镜 / 调色色轮 | 深黑/暗石墨底 + 三原色节点 | 专业影视后期工作站气场强，极克制不廉价 | 暗底三色圆点特指调色台，直接模仿会失去独立品牌识别 |
| **Topaz Photo AI / Video AI / Gigapixel** | 抽象折叠几何标 / 晶体 / 暗色工具徽章 | 深黑 + 高饱和电蓝/青/橙 | 单一主形体、强工业感 | 过度抽象导致与功能脱节，且高饱和暗黑电蓝风格常被 macOS 用户评价为非原生、偏跨平台 AI 工具 |
| **Upscayl** | 极简紫色图标 / 前后对照语义 | 高饱和亮紫 | 品牌色统一 | 亮紫+通用分屏容易与大众开源小工具或普通对比控件混同 |

### 核心洞察

真正优秀的 macOS 专业影像软件图标，不是画「AI 魔法光效」，也不是画「泛化 UI 按钮」，而是把**软件最核心的物理动作**凝练成**一个有体积、有层次、在小尺寸也站得住的单一视觉结构**：
- Compressor 表达「**压小**」；
- Final Cut Pro 表达「**剪接**」；
- **JiGuang Vision** 的核心动作则是「**将影像帧由小变大、由弱变锐、并在帧间连续补齐**」（超分放大 + 细节恢复 + RIFE 连续补帧）。

---

## 四、核心概念确立与主动淘汰记录

### 被主动评估并淘汰的方向

1. **所有历史遗留方向（彻底弃用）**：霓虹棱镜、玻璃球、青蓝紫光带、泛化左右分屏画框、单独放大镜、像素网格——全部存在 AI 生成感或与软件核心能力错位的问题。
2. **淘汰方向 A：精密镜头光圈 / 圆形镜头中的山景**
   - *淘汰理由*：圆形镜头/光圈在 macOS 生态中强绑定「相机拍摄 / 曝光控制」（Camera、Halide 等），无法表达超分放大与视频补帧；同时圆形玻璃元素在 Liquid Glass 渲染下极易被误读为被禁止的「玻璃球」。
3. **淘汰方向 B：四角取景裁切框（`┌ ┐ └ ┘`）**
   - *淘汰理由*：四角括号是截图、录屏、扫码、裁剪工具的通用符号（Screenshot、CleanShot 等），语义偏离影像增强与细节恢复。
4. **淘汰方向 C：带细密齿孔的电影胶片条**
   - *淘汰理由*：传统胶片两侧的小方孔在 16 px / 32 px 尺寸下只剩不足 1.5 px，必然糊成锯齿噪点，违背 Apple HIG 小尺寸可读性原则；且易被误读为视频播放器或剪辑软件。
5. **淘汰方向 D：等大叠放照片卡片 + 太阳小山**
   - *淘汰理由*：等尺寸叠放卡片 + 圆形太阳和对称三角山是通用「相册 / 图片占位符」符号（类似 `SF Symbols photo`），完全看不出「超分放大」与「高锐度细节恢复」。

### 最终确立的唯一核心概念：「阶跃超清画帧」（Escalating Cinema Frame Cascade）

将 JiGuang Vision 的四大能力收敛为**单一、直观、不可替代的雕塑化视觉隐喻**：

> **沿 45° 光学轴由左下向右上阶跃放大的三层宽画幅影像帧序列——从柔和退后的源帧，经由半透明 Liquid Glass 补帧过渡层，跃升为前景放大、边缘如刀锋般锐利的高清主画帧，主画帧内嵌简洁明锐的光影山脊影像。**

#### 1. 与产品功能的直接映射
- **图片超分 / 视频超分（由小到大、由弱到锐）**：三层宽画幅画框呈明确的等比阶跃放大（约 `1.0× → 1.32× → 1.72×` 线性放大，面积近 **3 倍**跃升），配合「沉静低反差源帧 → 半透过渡帧 → 高亮纯白主帧与锐利光影山脊」的清晰度递进，一眼读出「放大并恢复清晰细节」。
- **RIFE 视频补帧 / 先超分再补帧（连续帧序列）**：三帧沿同一空间轨迹等距推进，中间层采用 Apple 原生半透明 Liquid Glass 光学材质，直观体现「在原始帧与目标高清帧之间平滑插值生成过渡帧」的动态连续性。
- **真实摄影与影视载体（摒弃通用占位符）**：所有画帧均采用专业影像宽幅比例（约 `4:3 / 1.28:1` 电影画门比例，而非瘦长文档卡片）；主画帧内部不使用廉价「圆形太阳 + 对称三角」，而用摄影/影视锐度测试中最具代表性的**非对称刀锋光影山脊**（纯白受光雪面与深石墨背光岩面形成干净锐利的脊线交界），仅由 3 个大块填充几何形状构成，在 16 px 下依然极度锐利。

#### 2. 克制的大厂级配色体系（1 主品牌色 + 白 + 深石墨）

完全剔除霓虹渐变、紫青堆叠与发光光效，以工业光学器材与 Apple Pro Apps 的克制逻辑重塑「极光（JiGuang）」品牌基因：

| 角色 | 颜色名称 | 色值（Hex / sRGB） | 作用与克制原则 |
| --- | --- | --- | --- |
| **唯一主品牌色（浅色底板）** | Polar Slate-Teal（极光深青岩） | `#13505C`（Icon Composer `automatic-gradient`） | 既与系统蓝（Finder/Safari/Mail/Xcode）和开源亮紫（Upscayl）清晰区分，又低调呼应「极光」命名，零霓虹感 |
| **深色外观底板** | Obsidian Polar Slate（暗岩青黑） | `#0E2129`（`fill-specializations: dark`） | 深色模式下沉稳内敛，保持同一品牌色相血统 |
| **中性亮色（主画帧与受光面）** | Optical White（光学纯白） | `#F7FAFC` / `#FFFFFF` | 建立强轮廓与最高对比度，保证 16 px 清晰辨识 |
| **中性暗色（阴影面与源帧基底）** | Deep Studio Graphite（深石墨） | `#18232C` / `#1E3540` | 承载专业工作室重量感，与纯白受光山脊形成刀锋级锐度反差 |
| **辅助中间调（同色系玻璃/冰灰）** | Glacier Tint（同色系冰灰） | `#C6DEE4`（仅用于中间过渡帧与次级山脊反光） | 严格收敛在同一极光青灰家族内，绝不引入第二跳色 |

#### 3. 几何网格与分层结构（Illustrator → Icon Composer）

画布统一采用 Apple 规范的 `1024 × 1024` 方形未遮罩画布，所有核心图形严格落在 `[132, 892]` 光学安全区内，重心稳定对齐 `(512, 512)`：

1. **Background（由 Icon Composer 原生渲染）**：`automatic-gradient` 极光深青岩（深色模式自动切换暗岩青黑）。
2. **Group 1 — Source Frame（源低分帧，底层）**：
   - `01-source-frame.svg`：位于左下角的小尺寸宽幅画帧（约 `332 × 258`，圆角 `40`），采用沉稳低反差深青石墨实色填充，代表原始低分辨率/源帧。
3. **Group 2 — Interpolated Frame（RIFE 补帧过渡层，中层 Liquid Glass）**：
   - `02-interpolated-frame.svg`：沿对角轴居中放大一步的中尺寸宽幅画帧（约 `440 × 342`，圆角 `52`），浅冰灰实色底在 Icon Composer 中启用 `glass: true`、克制 `translucency` 与顶部 `specular` 边光，真实呈现出光学玻璃夹层质感。
4. **Group 3 — Enhanced Master Frame（超清主画帧，顶层核心）**：
   - `03-master-bezel.svg`：右上主视觉区的大尺寸纯白宽幅画帧主体（约 `576 × 448`，圆角 `66`，外框光学厚度饱满，确保 16 px 不碎裂）。
   - `04-master-scene-backdrop.svg`：主画帧内嵌沉静极光深青天空视口（同心内圆角 `44`）。
   - `05-master-ridge-shadow.svg`：主画帧内深石墨山脊暗面（大块填充几何）。
   - `06-master-ridge-light.svg`：主画帧内光学纯白受光锐利山脊面 + 冰灰次级棱面（仅 2 个精准矢量填充面，构成刀锋级清晰度焦点）。

---

## 五、Adobe Illustrator 矢量建模与 Apple Icon Composer 迭代调校实录

### 1. Adobe Illustrator 矢量源文件构建
使用本机 **Adobe Illustrator 2027（31.0.1）** 在 `1024 × 1024 px` RGB 方形未遮罩画布中建立完全可编辑的分层源文件与导出资源：
- 矢量源文件：[Resources/Brand/AppIcon.ai](../Resources/Brand/AppIcon.ai)（包含锁定隐藏的 `Reference_Grid_macOS_1024` 辅助参考网格、背景参考层与 7 个独立几何语义层）
- 完整分层 SVG：[Resources/Brand/AppIcon-layered.svg](../Resources/Brand/AppIcon-layered.svg)
- Icon Composer 独立分层矢量资源（`Resources/Brand/AppIcon.icon/Assets/`）：
  1. `01-source-frame.svg` — 左下源低分画帧（`352 × 276`，圆角 `44`，`#528692`）
  2. `02-interpolated-frame.svg` — 中间 RIFE 补帧过渡层（`462 × 362`，圆角 `56`，`#CAE4EB`）
  3. `03-master-bezel.svg` — 前景超清主画帧纯白外框（`578 × 452`，圆角 `70`，`#F9FBFC`）
  4. `04-master-sky.svg` — 同心内视口天空底（`506 × 380`，精确同心内圆角 `34 = 70 − 36`，`#145866`）
  5. `05-master-ridge-shadow.svg` — 完整落地深石墨山脊暗面（`#16232D`，底边精确贴合 `r = 34` 四分之一圆弧贝塞尔曲线，消除 `<clipPath>` 兼容性风险）
  6. `06-master-ridge-secondary.svg` — 左侧次山峰冰灰受光坡面（`#BCD8E0`，自然收束于主峰阴影脊之后）
  7. `07-master-ridge-light.svg` — 主峰光学纯白受光雪面（`#FFFFFF`，与深石墨暗面形成刀锋级清晰度脊线）

> 关键工艺细节：全山脊底轮廓由 `05-master-ridge-shadow.svg` 完整托底，受光棱面独立叠放其上，避免任意缩放倍率下出现 0.5 px 抗锯齿白缝；单层 SVG 全部剥离 Illustrator 导出的隐藏 `display="none"` 兄弟组，确保 CoreSVG 边界纯净。

### 2. Apple Icon Composer 四轮迭代自审与精调记录

- **v1（初版验证）**：首次导入 3 组 6 层并渲染全部六种系统外观。视觉审查发现两个问题：① `Master Bezel` 启用 `glass: true` 导致前景主画帧产生透底，中间玻璃层透过主画帧影响了山脊锐度；② 左峰高光棱面形态略显悬空，且底部源帧在 `TintedDark` 中亮度偏暗。
- **v2（Z 轴顺序实测 + 山脊几何重构）**：将次山峰受光面重绘为完全落地并自然贴合主峰暗面之后的建筑感山脊几何（消除悬空棱形），并提升源帧明度。实测确认 Icon Composer 27.3 `groups[]` 的前后层级规则为 **索引 0 在最前（前景）、末尾在最后（背景）**。
- **v3（确立前景不透明光学主体 + 中层真实 Liquid Glass）**：将 `Master HD Frame` 置于 `groups[0]` 并设 `translucency.enabled = false`、`specular = true`、`shadow.opacity = 0.55`；`Interpolated Frame` 置于 `groups[1]` 启用 `glass: true`、`translucency = 0.45`、`specular = true`；`Source Frame` 置于 `groups[2]`。六种系统外观层级立即清晰成立。
- **v4（最终定稿：光学留白与纵深精修）**：
  - 将三帧整体安全区略微内收至 `[134..890, 144..880]`（几何中心精确 `(512, 512)`），给右上与左下超椭圆圆角留出更从容的 Apple HIG 光学呼吸感；
  - 关闭最底层 `Source Frame` 的 `specular`（`opacity: 0.86`、`translucency: 0.28`），形成「柔和退后源帧 → 发光磨砂玻璃补帧 → 刀锋锐利超清主帧」的清晰三段景深递进；
  - 在真实 **Apple Icon Composer.app** 中打开 `Resources/Brand/AppIcon.icon` 复核图层结构与 Default / Dark / Mono 预览条，无任何报错或裁剪。

---

## 六、多场景视觉验证与打包集成校验报告

### 1. 多外观与多尺寸渲染审查
所有验证截图均已保存在项目目录 `docs/icon-redesign-verification/`：
- **六种系统外观对比**：[01-appearances-sheet.png](icon-redesign-verification/01-appearances-sheet.png)（`Default`、`Dark`、`ClearLight`、`ClearDark`、`TintedLight`、`TintedDark`）
  - `Default`：极光深青岩底板克制大气，三阶画帧层次与刀锋山脊反差鲜明；
  - `Dark`：自动切换至暗岩青黑底板（`#0E2028`），主画帧如校色监视器般清晰浮现；
  - `ClearLight` / `ClearDark`：纯无色 Liquid Glass 下三层雕塑景深与高光边缘立体分明；
  - `TintedLight` / `TintedDark`：单色着色后仍完整保留三阶放大轮廓与明暗山脊识别度。
- **小尺寸像素级可读性**：[02-small-sizes-sheet.png](icon-redesign-verification/02-small-sizes-sheet.png)（16 / 32 / 64 / 128 px，浅色与深色背景 1:1 及近邻放大）
  - 16 px：三阶梯递进轮廓与右上纯白高清画帧 + 黑白山脊清晰可辨，无发糊或糊团；
  - 32 px & 64 px：磨砂玻璃夹层、白框厚度与双峰脊线锐利干净。
- **Apple Icon Composer 实机界面**：[03-icon-composer-gui.png](icon-redesign-verification/03-icon-composer-gui.png)
- **Finder 实机视图（路径栏 16 px + 图标视图 128 px + 右侧预览栏）**：[04-finder-dist.png](icon-redesign-verification/04-finder-dist.png)
- **macOS Dock 实机同屏对比**：[05-dock-real.png](icon-redesign-verification/05-dock-real.png)（与 Xcode、Adobe Illustrator、Icon Composer 等系统及大厂应用并排，视觉尺寸 100% 一致，无套框缩放问题，品牌辨识度突出）

### 2. 打包集成与产物校验结果
- **配置文件更新**：
  - `packaging/Info.plist`：保留 `CFBundleIconFile = AppIcon.icns`，新增 `CFBundleIconName = AppIcon`。
  - `scripts/build-app.sh`：集成 `xcrun actool` 自动将 `Resources/Brand/AppIcon.icon` 编译为 `Contents/Resources/Assets.car`，同时继续由 `scripts/generate-app-icon.sh` 生成完整 10 档（16–1024 px）`Contents/Resources/AppIcon.icns` 并拷贝 `AppIcon.png`，兼顾 macOS 26/27 原生 Liquid Glass 与 macOS 13–15 向后兼容。
- **构建与校验产物**：
  - `dist/JiGuang Vision.app`（版本 `1.6.3` 构建 `179`）与 `dist/JiGuang-Vision.zip`
  - `Contents/Resources/Assets.car`（1.6 MB，经 `xcrun assetutil --info` 验证包含 `AppIcon` 16–1024 px、`IconGroup`、`Vector` 及 `NSAppearanceNameDarkAqua`）
  - `Contents/Resources/AppIcon.icns`（717 KB，经 `iconutil -c iconset` 验证完整包含 10 档尺寸：`16x16` 至 `512x512@2x`）
  - `Contents/Resources/AppIcon.png`（`1024 × 1024`，含透明通道 `hasAlpha: yes`，符合 macOS Big Sur–Sequoia 824/1024 光学网格规范）
  - `NSWorkspace.shared.icon(forFile:)` 经 LaunchServices 刷新后已实测解析出全新 Liquid Glass 图标（留存 `nsworkspace-16..512.png`）
  - `scripts/verify-release-artifacts.sh "dist/JiGuang Vision.app" "dist/JiGuang-Vision.zip"` 全部通过（版本、ZIP 安全路径、松散包与 ZIP 内容一致性、ad-hoc 签名、99 个动态库及嵌套 Mach-O、隔离 PATH、无界面启动探针 `JGV_RELEASE_LAUNCH_PROBE_OK`）。

