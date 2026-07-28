# JiGuang VOSR Core ML 模型包

这是 JiGuang Vision Mac 的可选生成式图片引擎。它只用于“生成式重绘（实验）”，不替换默认的忠实超分，也不参与视频处理。

## 使用边界

- 固定输出 4x，完全离线运行；输入不足 512 像素时会先建立 512 工作画布，较大图片使用 512×512、重叠 64 像素的分块融合。
- 生成式模型会创建输入中并不存在的新纹理。它可能改变五官、文字、标志、证件、产品结构和微小物体，不适合取证、医疗、档案或任何要求事实准确的任务。
- 使用模型即表示你同意遵守随包附带的 `STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt`，尤其是第 5 条和 Attachment A 的使用限制。你需要对生成内容及后续用途负责。

## 组成与来源

| Core ML 组件 | 原始来源 | 本项目所作修改 |
| --- | --- | --- |
| `VOSRDiT05BOneStep.mlmodelc` | VOSR 0.5B one-step checkpoint | 固定单步推理输入；转换为 Core ML ML Program；FP16 激活/权重后再做 INT8 linear weight-only 量化 |
| `VOSRDINOv2BLayer8.mlmodelc` | DINOv2 ViT-B/14 | 仅导出 VOSR 实际使用到的第 8 层特征；转换为 FP16 Core ML |
| `VOSRSD2Encoder.mlmodelc` | Stable Diffusion 2.1 Base VAE | 仅导出编码器；显式加入可复现噪声输入；转换为 FP16 Core ML |
| `VOSRLightDecoderExport.mlmodelc` | VOSR 提供的 SD2.1 lightweight decoder | 导出解码前向；转换为 FP16 Core ML |

VOSR 与 DINOv2 适用 Apache License 2.0，完整文本见 `VOSR-DINOV2-APACHE-2.0.txt`。Stable Diffusion 2.1 VAE 适用 CreativeML Open RAIL++-M，完整文本见 `STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt`。这些 `.mlmodelc` 是为 Apple Silicon 转换或裁剪的修改版本；上游项目没有为本转换包背书。

可审计来源：

- VOSR: <https://github.com/cswry/VOSR>，源码提交 `25fbf8e6cb9656b8991c24474f408bdce6fcb1b1`
- VOSR checkpoint: <https://huggingface.co/CSWRY/VOSR>
- DINOv2: <https://github.com/facebookresearch/dinov2>，源码提交 `7764ea0f912e53c92e82eb78a2a1631e92725fc8`
- Stable Diffusion 2.1 Base: <https://huggingface.co/stabilityai/stable-diffusion-2-1-base>
- Stable Diffusion 2 model license: <https://huggingface.co/sd2-community/stable-diffusion-2/blob/main/LICENSE-MODEL>
- Core ML conversion and optimization: <https://apple.github.io/coremltools/docs-guides/>

精确输入权重、转换产物文件大小和 SHA-256 见 `VOSR-COREML-MANIFEST.json`。

## 安装

将本目录作为 `vosr-coreml` 安装到：

`~/Library/Application Support/JiGuang Vision Mac/models/vosr-coreml`

从源码仓库可运行：

```bash
./scripts/install-generative-models.sh /path/to/JiGuang-VOSR-CoreML.zip
```
