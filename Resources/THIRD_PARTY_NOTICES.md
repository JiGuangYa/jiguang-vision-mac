# 版权与第三方组件声明

**JiGuang Vision** 由 **JiGuang** 开发。应用的产品代码与界面采用独立实现；第三方推理引擎、模型和系统框架按下列各自许可证使用。

本程序调用以下开源组件：

- FFmpeg — 随附的 FFmpeg 由 Homebrew 构建，启用 `--enable-gpl --enable-version3`（含 x264、x265 等 GPL 组件），整体按 GPL-3.0-or-later 分发：<https://ffmpeg.org/legal.html>
- Real-ESRGAN ncnn Vulkan 推理移植版 — MIT，Copyright © 2021 Xintao Wang
- Real-ESRGAN 官方模型权重 — BSD 3-Clause，Copyright (c) 2021, Xintao Wang
- RIFE ncnn Vulkan — MIT，Copyright © 2020 nihui
- ncnn — BSD 3-Clause，Copyright © Tencent
- MoltenVK / Vulkan — Apache 2.0 及各自组件许可证
- VOSR 0.5B one-step — Apache 2.0，Copyright 归 VOSR 作者与贡献者所有：<https://github.com/cswry/VOSR>
- DINOv2 ViT-B/14 — Apache 2.0，Copyright © Meta Platforms, Inc. and affiliates：<https://github.com/facebookresearch/dinov2>
- Stable Diffusion 2.1 VAE — CreativeML Open RAIL++-M，Copyright © 2022 Stability AI and contributors：<https://huggingface.co/stabilityai/stable-diffusion-2-1-base>
- Core ML / coremltools — Apple 平台框架及 BSD-3-Clause 工具：<https://github.com/apple/coremltools>

## FFmpeg 及其动态库的许可证与源代码

JiGuang Vision 以独立程序方式调用随附的 `ffmpeg` 与 `ffprobe`，不与其链接；应用自身的代码不受 GPL 约束。随附的 FFmpeg 及其加载的动态库均来自 Homebrew：

- 应用内 `Contents/Resources/licenses/BUNDLED-COMPONENTS.tsv` 逐个列出这些二进制文件对应的 Homebrew 包、版本、SPDX 许可证与上游源代码地址。
- 各包的许可证全文位于 `Contents/Resources/licenses/homebrew/<包名>/`。
- 每个正式 Release 都附带 `JiGuang-Vision-third-party-sources.tar.gz`，内含全部 GPL、LGPL 与 MPL 组件的对应源代码：上游源代码（按 Homebrew SBOM 校验 SHA-256）、构建所用的 Homebrew 配方（含 configure 参数）以及配方下载的补丁。
- 自该版本发布起三年内，任何获得本应用副本的人也可以通过本项目的 GitHub Issues 索取同一份源代码，仅收取不超过实际复制与传递成本的费用。

Real-ESRGAN 引擎基于官方源码构建并应用现代 ncnn 与 x2plus 分块对齐补丁；原有模型与 RIFE 二进制和模型来自各项目的官方 GitHub Releases。完整许可证随下载工具一同保存在 `vendor/licenses`，打包后位于应用的 `Contents/Resources/licenses`。

可选 VOSR Core ML 模型包是修改后的模型分发：VOSR DiT 已转换并做 INT8 weight-only 量化；DINOv2 只保留第 8 层所需输出；Stable Diffusion 2.1 VAE 只导出编码器并增加显式噪声输入；轻量解码器转换为 Core ML。模型包内含 `VOSR-COREML-README.md`、输入和产物 SHA-256 清单、Apache-2.0 与 CreativeML Open RAIL++-M 完整文本。使用者必须遵守 Open RAIL++-M 第 5 条及 Attachment A 的使用限制，并对输出用途负责。

用户应确保对输入素材拥有合法的处理、修改、导出和发布权限。AI 超分与补帧不会改变原素材版权归属。

## 照片快速模型来源

Real-ESRGAN 主仓库权重的版权声明和 BSD 3-Clause 许可证全文随应用附于 `Contents/Resources/licenses/REAL-ESRGAN-BSD-3-CLAUSE.txt`；这与 ncnn Vulkan 推理移植版的 MIT 许可证分别保留。

两个模型均由官方 Real-ESRGAN（BSD 3-Clause，Copyright (c) 2021, Xintao Wang）权重转换为 FP16 ncnn 模型，通过锁定的 `pnnx==20260526` 和 `ncnnoptimize` 生成。本仓库 `model-assets-v1` Release 分发转换产物；转换脚本及最终 bin/param 的 SHA-256 校验见 `scripts/build-x2plus-model.sh`、`scripts/build-general-v3-model.sh` 和 `scripts/setup-macos.sh`。

| 模型 | 官方权重 | 权重 SHA-256 |
| --- | --- | --- |
| realesrgan-x2plus | [RealESRGAN_x2plus.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.1/RealESRGAN_x2plus.pth) | `49fafd45f8fd7aa8d31ab2a22d14d91b536c34494a5cfe31eb5d89c2fa266abb` |
| realesr-general-wdn-x4v3 | [realesr-general-wdn-x4v3.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-wdn-x4v3.pth) | `1641f8c4464b9f097c9fdda5589273713f67cf59f3d909e0bd688f0cee269dca` |

x2plus 的 pixel-unshuffle 在导出时等价改写为固定卷积，并检查结果一致性；运行时把边缘分块补齐到偶数尺寸。WDN x4v3 保留官方弱降噪 SRVGGNetCompact 结构。两条导出路径均检查动态输入尺寸下 TorchScript 与原模型的误差。

## 内置忠实超分模型的 Core ML 转换

JiGuang Vision 将下列权重转换为 macOS 13 及以上版本的 FP16 Core ML MLProgram，采用固定尺寸的 RGB 多维数组，输出限制在 [0, 1]，并编译为 `.mlmodelc`。原始权重未经重新训练。`scripts/build-coreml-models.sh` 与 `scripts/export-coreml-models.py` 校验原始文件的 SHA-256，并将编译产物的大小、哈希和实测结果写入 `manifest.json`。

- [2xNomosUni_span_multijpg_ldl](https://huggingface.co/Phips/2xNomosUni_span_multijpg_ldl) 由 [Philip Hofmann](https://github.com/Phhofm/models/releases/tag/2xNomosUni_span_multijpg_ldl) 训练并按 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 发布。转换时将训练分支合并为推理卷积，固定输入为 512 × 512 像素。
- [SPAN](https://github.com/hongyuanyu/SPAN) 架构由 Cheng Wan、Hongyuan Yu 等人提出，上游实现采用 [Apache-2.0](https://github.com/hongyuanyu/SPAN/blob/main/LICENSE.txt)。署名、修改说明及两份许可证全文见 `SPAN-CC-BY-4.0.txt`。
- 其余八个模型来自 [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN)（BSD-3-Clause，Copyright (c) 2021, Xintao Wang）。[AnimeVideo v3](https://github.com/xinntao/Real-ESRGAN/blob/master/docs/model_zoo.md) 只有一个原生 4× 网络。官方 [ncnn macOS 发行包](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-macos.zip) 的三个倍率共用相同的卷积权重，2× 和 3× 分别在残差相加后做 0.5 倍和 0.75 倍双三次重采样。转换脚本从对应的 ncnn 文件还原这两条计算路径，并对三个倍率分别运行原版 ncnn 图核对结果。

| Core ML 模型 | 原始权重 | 权重 SHA-256 |
| --- | --- | --- |
| span-photo-x2 | [2xNomosUni_span_multijpg_ldl.safetensors](https://huggingface.co/Phips/2xNomosUni_span_multijpg_ldl/resolve/main/2xNomosUni_span_multijpg_ldl.safetensors) | `a3d35e01b8b71b4b3041ad1686f8ebd7bc4e1f3a10378319c2ac61c78b67012a` |
| realesr-general-wdn-x4v3 | [realesr-general-wdn-x4v3.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-wdn-x4v3.pth) | `1641f8c4464b9f097c9fdda5589273713f67cf59f3d909e0bd688f0cee269dca` |
| realesrgan-x2plus | [RealESRGAN_x2plus.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.1/RealESRGAN_x2plus.pth) | `49fafd45f8fd7aa8d31ab2a22d14d91b536c34494a5cfe31eb5d89c2fa266abb` |
| realesrnet-x4plus | [RealESRNet_x4plus.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.1/RealESRNet_x4plus.pth) | `a820b9bde89a874d7599d545567308ce6c128fc8754a53208eda016d40aa81df` |
| realesrgan-x4plus | [RealESRGAN_x4plus.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth) | `4fa0d38905f75ac06eb49a7951b426670021be3018265fd191d2125df9d682f1` |
| realesrgan-x4plus-anime | [RealESRGAN_x4plus_anime_6B.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth) | `f872d837d3c90ed2e05227bed711af5671a6fd1c9f7d7e91c911a61f155e99da` |
| realesr-animevideov3-x2 | [realesr-animevideov3-x2.bin](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-macos.zip) | `548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d` |
| realesr-animevideov3-x3 | [realesr-animevideov3-x3.bin](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-macos.zip) | `548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d` |
| realesr-animevideov3-x4 | [realesr-animevideov3.pth](https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-animevideov3.pth) | `b8a8376811077954d82ca3fcf476f1ac3da3e8a68a4f4d71363008000a18b75d` |

| AnimeVideo v3 官方 ncnn 计算图 | SHA-256 |
| --- | --- |
| realesr-animevideov3-x2.param | `b88ff4f00ebf019a7fdac17fdd45a7fd3665d37509efc5baf2e4da2e24420a04` |
| realesr-animevideov3-x3.param | `d1a5755008791d09b57e3425fc9dd0bd26b00fdf79c606210bc0e693f8230881` |
| realesr-animevideov3-x4.param | `850a248e7c14c27e5bd8cf7265113a9441036a7db63963bb8aa5169d788a435e` |
