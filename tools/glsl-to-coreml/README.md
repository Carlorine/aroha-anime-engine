# 工具 1：动漫高清滤镜 (`.glsl`) → 苹果 AI 芯片 (Core ML ANE) 转换器

把 mpv / IINA 社区广泛使用的开源动漫高清滤镜（`Anime4K` 与 `ArtCNN` `.glsl` 文件）自动提取卷积权重，转换成 100% 运行在 **Apple Neural Engine（苹果神经网络引擎 ANE）** 上的 FP16 Core ML 模型，**同时支持 `macOS`、`iOS`、`iPadOS` 与 `tvOS`**，并支持导出任意长宽比分辨率。

## 快速使用（在 macOS 上运行）

需要安装 Xcode Command Line Tools（提供 `xcrun coremlcompiler` 和 `swiftc`）。推荐使用 `uv` 免配环境一键运行：

### 1. 核验仓库自带的 4 个现成模型（无需安装 `coremltools`）

```bash
uv run --no-project --python 3.12 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/verify.py
```

自动编译 `Check.swift`，核验每个算子是否 100% 调度至 `ANE`，并与独立的高精度参考实现比对像素误差（平均误差 `< 0.06 / 255`）。

### 2. 重新导出标准 1080p / 720p 模型

```bash
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/export.py
```

### 3. 导出剧场版宽银幕、4:3 老番、手机端 `540p` 或 `iOS 17` 兼容模型

支持任意满足「宽度为 8 的倍数、高度为偶数」的 `宽x高` 分辨率，以及 `--target macos14|macos15|ios17|ios18` 部署目标：

```bash
# 示例：为 iOS 17+ / macOS 14+ 导出剧场版宽银幕 (1920x800)、4:3 老番 (1440x1080) 与移动端 540p (960x540)
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' \
  python tools/glsl-to-coreml/export.py M5 ArtCNN \
  --sizes 1920x800 1440x1080 960x540 \
  --target ios17 \
  --out ./custom-models
```

非 16:9 模型会自动命名为 `<风格>_<宽>x<高>.mlmodelc`（如 `ArtCNN_1920x800.mlmodelc`），放进 App Bundle 后即可被 [`aroha_neural.h`](../../plugin/mpv-apple-engine/aroha_neural.h) 自动识别加载。
