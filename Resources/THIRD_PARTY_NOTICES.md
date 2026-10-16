# 版权与第三方组件声明

**JiGuang Vision** 由 **JiGuang** 开发。应用的产品代码与界面采用独立实现；第三方推理引擎、模型和系统框架按下列各自许可证使用。

本程序调用以下开源组件：

- FFmpeg — 随附的 FFmpeg 由 Homebrew 构建，启用 `--enable-gpl --enable-version3`（含 x264、x265 等 GPL 组件），整体按 GPL-3.0-or-later 分发：<https://ffmpeg.org/legal.html>
- Real-ESRGAN ncnn Vulkan — MIT，Copyright © 2021 Xintao Wang
- RIFE ncnn Vulkan — MIT，Copyright © 2020 nihui
- ncnn — BSD 3-Clause，Copyright © Tencent
- MoltenVK / Vulkan — Apache 2.0 及各自组件许可证
- VOSR 0.5B one-step — Apache 2.0，Copyright 归 VOSR 作者与贡献者所有：<https://github.com/cswry/VOSR>
- DINOv2 ViT-B/14 — Apache 2.0，Copyright © Meta Platforms, Inc. and affiliates：<https://github.com/facebookresearch/dinov2>
- Stable Diffusion 2.1 VAE — CreativeML Open RAIL++-M，Copyright © 2022 Stability AI and contributors：<https://huggingface.co/stabilityai/stable-diffusion-2-1-base>
- Core ML / coremltools — Apple 平台框架及 BSD-3-Clause 工具：<https://github.com/apple/coremltools>
- Sparkle 2 — MIT 及随附外部组件许可证，Copyright © Sparkle Project contributors：<https://github.com/sparkle-project/Sparkle>

## FFmpeg 及其动态库的许可证与源代码

JiGuang Vision 以独立程序方式调用随附的 `ffmpeg` 与 `ffprobe`，不与其链接；应用自身的代码不受 GPL 约束。随附的 FFmpeg 及其加载的动态库均来自 Homebrew：

- 应用内 `Contents/Resources/licenses/BUNDLED-COMPONENTS.tsv` 逐个列出这些二进制文件对应的 Homebrew 包、版本、SPDX 许可证与上游源代码地址。
- 各包的许可证全文位于 `Contents/Resources/licenses/homebrew/<包名>/`。
- 每个正式 Release 都附带 `JiGuang-Vision-third-party-sources.tar.gz`，内含全部 GPL、LGPL 与 MPL 组件的对应源代码：上游源代码（按 Homebrew SBOM 校验 SHA-256）、构建所用的 Homebrew 配方（含 configure 参数）以及配方下载的补丁。
- 自该版本发布起三年内，任何获得本应用副本的人也可以通过本项目的 GitHub Issues 索取同一份源代码，仅收取不超过实际复制与传递成本的费用。

Real-ESRGAN 与 RIFE 二进制和模型来自各项目的官方 GitHub Releases。完整许可证随下载工具一同保存在 `vendor/licenses`，打包后位于应用的 `Contents/Resources/licenses`。

可选 VOSR Core ML 模型包是修改后的模型分发：VOSR DiT 已转换并做 INT8 weight-only 量化；DINOv2 只保留第 8 层所需输出；Stable Diffusion 2.1 VAE 只导出编码器并增加显式噪声输入；轻量解码器转换为 Core ML。模型包内含 `VOSR-COREML-README.md`、输入和产物 SHA-256 清单、Apache-2.0 与 CreativeML Open RAIL++-M 完整文本。使用者必须遵守 Open RAIL++-M 第 5 条及 Attachment A 的使用限制，并对输出用途负责。

用户应确保对输入素材拥有合法的处理、修改、导出和发布权限。AI 超分与补帧不会改变原素材版权归属。
