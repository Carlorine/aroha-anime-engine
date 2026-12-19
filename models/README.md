# 现成苹果 AI 芯片（Core ML ANE）动漫超分模型

如果你不想装 Python 环境重新转换，[`prebuilt/`](prebuilt/) 目录里已经放好了 **4 个编译完毕、总大小仅 240 KB** 的苹果 Core ML 模型，**原生同时支持 `macOS 15+`、`iOS / iPadOS 18+` 与 `tvOS 18+`**，直接拖进 Xcode 资源目录就能调用苹果神经网络引擎（ANE）做 2 倍动漫高清放大。

> **命名提示**：`M5_720` / `M5_1080` 中的 `M5` 指代 Aroha 第五版 **`Anime4K Medium`（`Restore_CNN_M + Upscale_CNN_x2_M`）锐利拉线配方**，并非绑定苹果 M5 处理器——在 **M1～M5 全系 Mac** 及支持 ANE 的 **iPhone / iPad** 上均可原生硬件加速运行。

## 1. 四个现成模型一览

| 模型文件夹 | 画风特点 | 输入分辨率 | 输出分辨率 | 输入格式 | ANE 算子命中率 | 基准样机热身中位耗时 | 与原版滤镜平均像素误差 |
|---|---|---|---|---|---|---|---|
| `M5_720.mlmodelc` | **锐利拉线**（去模糊+线条收紧，Anime4K 双模型串联） | `1280 × 720` | `2560 × 1440` | `rgb`: FP16 `[1, 3, 720, 1280]` (`0~1`) | `50 / 50` (100%) | `8.43 ms` | `0.035 / 255` |
| `M5_1080.mlmodelc` | **锐利拉线**（适合 1080p 原帧率省电或高配芯片高刷播放） | `1920 × 1080` | `3840 × 2160` | `rgb`: FP16 `[1, 3, 1080, 1920]` (`0~1`) | `50 / 50` (100%) | `17.79 ms` | `0.035 / 255` |
| `ArtCNN_720.mlmodelc` | **忠实纯净放大**（尊重原画笔触不过度削线，ArtCNN C4F16） | `1280 × 720` | `2560 × 1440` | `luma`: 单通道 FP16 `CVPixelBuffer` | `14 / 14` (100%) | `4.18 ms` | `0.059 / 255` |
| `ArtCNN_1080.mlmodelc` | **忠实纯净放大**（极快，1080p 开 48fps 双倍补帧也能稳跑 ANE） | `1920 × 1080` | `3840 × 2160` | `luma`: 单通道 FP16 `CVPixelBuffer` | `14 / 14` (100%) | `9.18 ms` | `0.059 / 255` |

## 2. Swift 调用示例（macOS / iOS / iPadOS 通用）

```swift
import CoreML

let config = MLModelConfiguration()
// 优先调度至 Apple Neural Engine (ANE)，解放显卡 (GPU)
config.computeUnits = .cpuAndNeuralEngine

let modelURL = Bundle.main.url(forResource: "ArtCNN_1080", withExtension: "mlmodelc")!
let model = try await MLModel.load(contentsOf: modelURL, configuration: config)
```

需要零拷贝 `CVPixelBuffer`（8-bit `NV12` / 10-bit `P010`）直接接入播放器并带设备自动测速路由？直接引入零依赖单头文件 [`../plugin/mpv-apple-engine/aroha_sr.h`](../plugin/mpv-apple-engine/aroha_sr.h) 即可（详见 [`../PORTING.md`](../PORTING.md)）。

## 3. 导出剧场版宽银幕（`1920×800`）、4:3 老番或 `iOS 17` 模型

前往 [`../tools/glsl-to-coreml/`](../tools/glsl-to-coreml/)，使用 `--sizes 1920x800 1440x1080 960x540` 或 `--target ios17` 一行命令即可从 [`shaders/`](shaders/) 导出任意尺寸的 Core ML 模型。
