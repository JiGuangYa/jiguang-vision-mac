# 超分模型评测与产品取舍

本文记录候选模型在当前目标机器（Apple M5 MacBook Air、16 GB 统一内存）上的真实验证结果。产品不会只按论文榜单宣称“最强”，而是同时考察输出稳定性、延迟、内存、可离线分发性和授权。

## 当前发布路线

| 产品选项 | 后端 | 选择理由 |
| --- | --- | --- |
| 照片增强（锐利） | Real-ESRGAN x4plus | 感知纹理更鲜明，适合普通真实照片 |
| 照片保真（自然） | Real-ESRNet x4plus | 官方 MSE 权重，减少 GAN 纹理臆造，提供结构优先路线 |
| 动漫视频（快速） | RealESR AnimeVideo-v3 | 多倍率原生权重，连续帧速度优先 |
| 动漫插画（细节） | Real-ESRGAN x4plus-anime | 漫画和 AI 插画线稿更稳定 |
| 生成式重绘（实验） | VOSR 0.5B one-step / Core ML | 独立的创意重建路线；感知细节优先，固定图片 4x，可能改变事实结构 |

Real-ESRNet 来自 [Real-ESRGAN 官方模型库](https://github.com/xinntao/Real-ESRGAN/blob/master/docs/model_zoo.md)。模型文件在构建和安装前都进行 SHA-256 校验。

## HAT-S 与 Apple GPU 验证

验证了 [HAT 官方仓库](https://github.com/XPixelGroup/HAT) 的 HAT-S x4 官方权重：9,621,183 个可训练参数。除了 PyTorch MPS，还完成了完整 MLX 0.32.0 前向实现和 864 个权重/缓冲张量转换，覆盖 HAB、CAB、移位窗口注意力、重叠交叉注意力和像素重排。

精确 FP32 模式下，MLX 与 PyTorch MPS 的平均绝对误差约为 8.5e-7，64×64、128×128、256×256 输入的代表性加速分别约 5.6%、3.0%、8.8%。这证明 MLX 路线在数值上可行，但提升尚不足以抵消新运行时、较大 tile 的更高峰值内存和实测波动。MLX 默认 TF32 会把 64×64 输出的最大误差放大到约 0.023，必须关闭；FP16 和 BF16 虽可把 64×64 推理压到约 0.086–0.088 秒，却分别出现 0.231 和 0.014 的平均绝对误差，均被质量门槛否决。详细数字见 [BENCHMARKS.md](BENCHMARKS.md)。

Core ML 方向也尝试了固定尺寸 TorchScript、`torch.export`、单 RHAG 与完整网络转换，coremltools 转换阶段出现约 95 GB 虚拟内存足迹并被系统终止。原生 MLX Swift 仍需完整 Xcode 来编译 Metal shader，而当前可复现构建环境只有 Xcode Command Line Tools；发布应用也不能要求用户另装 Python。综合速度、内存、构建与分发条件，当前版本不把 HAT-S 包装成默认模型。只有原生可分发实现通过真实照片、文字、人脸、动漫和大图压力门槛后才会进入产品。

## VOSR 0.5B 一步生成式路线

从 [VOSR 官方仓库](https://github.com/cswry/VOSR) 与 [官方权重](https://huggingface.co/CSWRY/VOSR) 选择了 0.5B one-step 模型。完整链路包括 Stable Diffusion 2.1 VAE 编码器、DINOv2-B 第 8 层视觉特征、一步 DiT 和轻量解码器；四部分均转换为原生 Core ML ML Program，其中 DiT 使用 INT8 linear weight-only 量化。发布引擎不调用 Python，模型与图片都留在本机。

先对官方 PyTorch 实现做了 CPU/MPS 同噪声核对：FP32 像素 MAE 为 0.000127/255、PSNR 87.09 dB、SSIM 0.99999949，排除了 Apple GPU 算子造成的可见偏差。随后在一组 128→512 的合成退化骑士裁切上比较默认忠实路线和原生 Swift/Core ML 生成式路线：

| 路线 | PSNR ↑ | SSIM ↑ | LPIPS ↓ | 解读 |
| --- | ---: | ---: | ---: | --- |
| Real-ESRGAN 忠实超分 | 18.8104 | 0.507260 | 0.271157 | 结构指标更高 |
| VOSR Core ML 生成式 | 18.7573 | 0.410910 | 0.224958 | 感知距离更低，但结构偏离更多 |

这组结果说明两条路线优化目标不同：VOSR 的 LPIPS 更好，不能解读成“恢复得更真实”；PSNR/SSIM 反而更低。产品因此把 VOSR 放在单独的“生成式重绘（实验）”选项中，固定 4x、使用独立 `-GenAI-4x.png` 文件名，并持续警告人脸、文字、标志和证件可能被改写。应用内的“忠实 / 生成式局部对比”会自动选择同一个 128×128 主体区域，同时输出两种 512×512 结果，让用户按自己的素材直接判断，而不是依赖统一的“最强模型”口号。

完整 Core ML 链在 512×512 单块上的代表性热推理约 0.75 秒，首次载入约 28 秒；INT8 模型包约 681 MB，实测 Swift 进程峰值约 578 MB。小图会先建立至少 512 像素的工作画布再缩回目标 4x；大图用 512 tile、64 像素重叠和全局坐标噪声，使相邻分块在重叠区共享随机场。40,000,000 工作像素硬上限为 16 GB 统一内存留出模型与输出画布余量。

模型包把 VOSR/DINOv2 的 Apache-2.0 与 Stable Diffusion 2.1 的 CreativeML Open RAIL++-M 许可证、上游提交、输入权重 SHA-256、Core ML 图和权重 SHA-256 一并分发。该模式只进入图片路径，不影响忠实图片、视频超分、RIFE 或音轨处理。

## 仍在观察的生成式与视频扩散候选

[OSEDiff](https://github.com/cswry/OSEDiff) 是另一条一步扩散式真实图像超分路线，[SeedVR](https://github.com/ByteDance-Seed/SeedVR) 是面向视频恢复的扩散模型。SeedVR 的依赖与规模仍不适合作为 16 GB Mac 的默认离线视频引擎；视频生成模型还必须额外通过跨帧身份稳定、闪烁和长视频内存门槛。在这些门槛完成前，不把视频扩散混入现有 RIFE/Real-ESRGAN 工作流。

## 发布门槛

新模型只有同时满足以下条件才会进入默认应用：

1. 官方或可审计权重，授权允许分发；
2. Apple Silicon 本地离线执行，不依赖用户另装 Python 或 Homebrew；
3. 真实照片、漫画、文字、人脸和视频连续性分别验收；生成式路线必须独立标识，不冒充事实恢复；
4. 16 GB 统一内存机器不会因大图或长视频失控；
5. 输出失败、尺寸错误、黑帧、音轨丢失都能被自动检测。
