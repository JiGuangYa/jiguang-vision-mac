# 更新记录

本文档遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 的结构，版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [1.0.1] - 2026-07-28

### 优化

- 生成式 Core ML 张量直接转换并合并 RGB 归一化，减少中间数组、内存峰值和重复遍历；固定输入、seed 与校色设置的输出保持逐字节一致。
- 生成式多分块融合复用水平羽化权重，避免每一行重复计算相同权重。
- 同一次视频批量任务会按输出尺寸、编码格式和质量档复用已验证的编码器，避免后续同配置视频重复启动 FFmpeg 预检进程。

## [1.0.0] - 2026-07-28

### 新增

- 原生 macOS 图片超分、视频超分、RIFE 补帧与组合处理工作流。
- Real-ESRGAN 照片、保真、动漫视频和动漫插画模型路线。
- 可选 VOSR Core ML 生成式图片重绘与双引擎局部对比。
- 批量故障隔离、原子输出、异常恢复、诊断导出和本地模型建议。
- 图片及视频质量闸门、音轨无损保留和 VideoToolbox 两级预检。

### 变更

- 产品正式命名为 JiGuang Vision Mac，作者为 JiGuang。
- Real-ESRGAN 模型安装源统一改为官方上游发行包。
