# 第 2 轮调研：同类开源软件值得学习的地方（2026-12-26）

方法：读各项目 README、近期 Release 说明和按 👍 排序的 issue；在本机（M4、macOS 27.3）实测发布版 v1.6.3 和 Apple `VTFrameProcessor`。星数为当天 GitHub 数据。

| 项目 | 星数 | 许可 | 看点 |
| --- | --- | --- | --- |
| [Upscayl](https://github.com/upscayl/upscayl) | 54.9k | AGPL-3.0 | 粘贴、自定义宽度、镜头对比、多语言；最高票需求是嵌套文件夹批量 |
| [LosslessCut](https://github.com/mifi/lossless-cut) | 47.6k | GPL-2.0 | 逐轨保留、入点出点 |
| [HandBrake](https://github.com/HandBrake/HandBrake) | 25.6k | GPL-2.0 | 预设、命名模板、CFR、去隔行、字幕、复制日期 |
| [Video2X](https://github.com/k4yt3x/video2x) | 23.3k | AGPL-3.0 | 按时间戳计算帧、元数据复制、处理中增删任务、完成后动作 |
| [Waifu2x-Extension-GUI](https://github.com/AaronFeng753/Waifu2x-Extension-GUI) | 17.4k | 自定义 | 文件名模板、保留日期、GIF |
| [Final2x](https://github.com/EutropicAI/Final2x) | 7.4k | BSD-3 | 自定义模型 |
| [REAL Video Enhancer](https://github.com/TNTwise/REAL-Video-Enhancer) | 2.5k | AGPL-3.0 | HDR、字幕编码选项、去噪与去压缩模型、显示比例 |
| [ALH Pro](https://github.com/AlLHHH/ALH-Pro) | 0.5k | GPL-3.0 | 动画去重复帧后再补帧 |
| [Quantum Upscaler](https://github.com/exalandru/Quantum-Upscaler) | 新 | Apache-2.0 | 入点出点、区域预览、ProRes、多模型 |
| [Redshift](https://github.com/PandaUprising/Redshift) | 新 | 非商用 | VideoToolbox 补帧、目标帧率、慢动作 |

只学习做法和交互，不复制 GPL / AGPL / 非商用项目的源码。

## 本轮 10 点

| # | 学什么 | 学自 | 批次 |
| --- | --- | --- | --- |
| 1 | 竖拍视频、像素比例正确处理 | HandBrake、REAL Video Enhancer | A |
| 2 | 可变帧率自动转恒定帧率 | HandBrake、Video2X | A |
| 3 | 先检测再去隔行 | HandBrake | A |
| 4 | HDR / 10-bit 明确转换为 SDR | HandBrake、REAL Video Enhancer | A |
| 5 | 保留字幕、附件，支持 MKV | HandBrake、LosslessCut | B |
| 6 | Apple 系统补帧引擎 | Redshift | C |
| 7 | 目标帧率与慢动作 | ALH Pro、Redshift | C |
| 8 | 自定义图片尺寸 | Upscayl | D |
| 9 | 命名模板、保留文件夹结构与日期 | HandBrake、Upscayl、Waifu2x-Extension-GUI | D |
| 10 | 预设、粘贴、拖出、Finder 服务 | HandBrake、Upscayl | E |

实测发现的已发布缺陷：
- 带旋转标记的视频跑完全部处理后在验收失败，没有输出（手机竖拍视频）。
- 非方形像素素材输出后丢失 SAR，画面被压扁。
- 隔行素材没有去隔行。

本机 `VTFrameRateConversion` 实测：1080p 约 25 ms/帧（普通）、31 ms/帧（质量），4K 约 105 ms/帧。系统超分只有 4×、输入不超过 1920×1080，且要系统先下载模型。

## 本轮范围调整

- 随 v1.7.0 发布：C（第 6、7 点）和 D（第 8、9 点）。
- 随 v1.8.0 发布：A（第 1–4 点），重写后不再生成中间视频。
- 随 v1.9.0 发布：E（第 10 点）。快捷指令（App Intents）没有做：SwiftPM 打包缺少元数据提取步骤。
- 随 v1.10.0 发布：B（第 5 点），以及从候选里提前做的运行中队列与暂停（F）、动图与 JPEG XL（G）、处理范围与试做（H）。B、F、G、H 由 Codex 起草，核心部分由 Claude 重写；发布前由 Codex 只读复审三次，确认的问题都已修复。
- v1.9.0 发布前由 Codex 只读复审了 A 和 E，5 条发现都已修复：缺亮度曲线标记的 BT.2020 视频没有说明、预设文件没有写锁、预设名称可带控制字符、任意角度旋转没写方向、粘贴图片没有像素上限。
- 未处理：任意角度旋转同时又是隔行的视频，会先旋转再去隔行。这种素材很少见。
- C 复审时修正了长视频分段补帧丢帧、慢动作在静止画面上误报冻结的问题；D 复审时修正了总像素上限误伤按倍率放大、扫描文件夹会改动用户设置的问题。

## 后续轮次候选

- ProRes / 10-bit 输出；仅补帧时完整保留 HDR
- 动画去重复帧后再补帧；视频降噪、去压缩痕迹
- 自定义 ncnn 模型导入；Real-CUGAN；系统超分引擎
- 16-bit TIFF
- 保留封面图和时间码轨；裁剪图形字幕
- 英文界面（会碰所有界面文件，单独一轮做）
- 处理历史与统计；CLI JSON 进度；Homebrew cask
- 补帧全流程不落盘（管道直连，省掉中间 PNG）
