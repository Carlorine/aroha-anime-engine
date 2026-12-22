# 工具 1：动漫高清滤镜 (`.glsl`) → 苹果 AI 芯片 (Core ML ANE) 转换器

从 `Anime4K` 和 `ArtCNN` 的 `.glsl` 滤镜提取卷积权重，转换成面向 Apple Neural Engine（ANE）的 FP16 Core ML 模型。模型支持 macOS、iOS、iPadOS 和 tvOS，可按片源分辨率导出。

## 快速使用（在 macOS 上运行）

在 Apple Silicon Mac 上安装 Xcode Command Line Tools 即可。装有完整 Xcode 时使用 `xcrun coremlcompiler`；找不到它时通过 Core ML 框架编译。后者可能不生成 `metadata.json`，如需重新制作播放器发布包中的四个标准模型，请用完整 Xcode。以下命令从仓库根目录运行。

### 1. 核验仓库自带的 4 个现成模型（无需安装 `coremltools`）

```bash
uv run --no-project --python 3.12 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/verify.py
```

默认目录必须包含四个标准模型。脚本检查 Core ML 计算计划中非常量算子是否都首选 ANE，并实际执行推理，与独立参考实现比较左上角 128×128 区域（按 255 计，平均误差 < 1，P99 < 4）。计算计划不等于运行时硬件占用。极小模型如 64×64 的 ArtCNN 可能通过精度检查，但因设备不首选 ANE 而未通过完整验证。

### 2. 重新导出标准 1080p / 720p 模型

```bash
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/export.py
```

### 3. 导出剧场版宽银幕、4:3 老番、手机端 `540p` 或 `iOS 17` 兼容模型

宽高均须至少 64，宽度为 8 的倍数、高度为偶数。支持 `--target macos14|macos15|ios17|ios18` 部署目标：

```bash
# 示例：为 iOS 17+ / macOS 14+ 导出剧场版宽银幕 (1920x800)、4:3 老番 (1440x1080) 与移动端 540p (960x540)
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' \
  python tools/glsl-to-coreml/export.py M5 ArtCNN \
  --sizes 1920x800 1440x1080 960x540 \
  --target ios17 \
  --out ./custom-models

# 自定义目录可只包含一个系列或尺寸；空目录会报错
uv run --no-project --python 3.12 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/verify.py --models ./custom-models
```

非 16:9 模型会自动命名为 `<风格>_<宽>x<高>.mlmodelc`（如 `ArtCNN_1920x800.mlmodelc`），放进 App Bundle 后即可被 [`aroha_neural.h`](../../plugin/mpv-apple-engine/aroha_neural.h) 自动识别加载。
