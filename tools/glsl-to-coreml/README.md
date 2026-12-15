# 工具 1：动漫高清滤镜 (`.glsl`) → 苹果 AI 芯片 (Core ML ANE) 转换器

把 mpv / IINA 社区广泛使用的开源动漫高清滤镜（`Anime4K` 与 `ArtCNN` `.glsl` 文件）自动提取卷积权重，转换成 100% 运行在 **Apple Neural Engine（苹果神经网络引擎 ANE）** 上的 FP16 Core ML 模型。

## 为什么做这个小工具？

平时在 Mac 上用播放器开 `Anime4K` 或 `ArtCNN`，所有计算都压在显卡（GPU）上，轻薄本很快发烫掉电；而苹果芯片自带的 AI 神经引擎（ANE）看视频时却完全闲着。这个脚本直接解析 `.glsl` 着色器里的数学权重，生成苹果原生 `.mlmodelc` 模型，并且附带逐像素精度与耗时核验脚本。

## 快速使用（在 macOS 上运行）

需要安装了 Xcode Command Line Tools（提供 `xcrun coremlcompiler` 和 `swiftc`）。推荐使用 `uv` 免配环境一键运行：

### 1. 直接核验仓库自带的 4 个现成模型（无需安装 `coremltools`）

```bash
uv run --no-project --python 3.12 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/verify.py
```

它会编译 `Check.swift`，检查每个算子是否被苹果调度到 `ANE`，并用独立的高精度参考实现比对输出画面误差（平均误差 `< 0.06 / 255`，肉眼零差别）。

### 2. 从 `.glsl` 源码重新导出并编译模型

```bash
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' python tools/glsl-to-coreml/export.py
```

也可以自定义目标分辨率（例如生成 `900p` 模型或指定输出目录）：

```bash
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' \
  python tools/glsl-to-coreml/export.py M5 ArtCNN --heights 720 900 1080 --out ./my-models
```
