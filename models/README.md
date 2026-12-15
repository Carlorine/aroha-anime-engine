# 现成苹果 AI 芯片（Core ML ANE）动漫超分模型

如果你不想装 Python 环境重新转换，[`prebuilt/`](prebuilt/) 目录里已经放好了 **4 个编译完毕、总大小仅 240 KB** 的苹果 Core ML 模型，直接拖进 macOS / iOS 项目的 Xcode 资源目录就能调用苹果神经网络引擎（ANE）做 2 倍动漫高清放大。

## 1. 四个现成模型一览

| 模型文件夹 | 画风特点 | 输入分辨率 | 输出分辨率 | 输入格式 | ANE 算子命中率 | M5 Air 单帧热身中位耗时 | 与原版滤镜平均像素误差 |
|---|---|---|---|---|---|---|---|
| `M5_720.mlmodelc` | **锐利拉线**（去模糊+线条收紧，基于 Anime4K Restore_M + Upscale_M 双模型串联） | `1280 × 720` | `2560 × 1440` | `rgb`: FP16 `[1, 3, 720, 1280]` (`0~1`) | `50 / 50` (100%) | `8.43 ms` | `0.035 / 255` |
| `M5_1080.mlmodelc` | **锐利拉线**（适合 1080p 24fps 原帧率省电播放） | `1920 × 1080` | `3840 × 2160` | `rgb`: FP16 `[1, 3, 1080, 1920]` (`0~1`) | `50 / 50` (100%) | `17.79 ms` | `0.035 / 255` |
| `ArtCNN_720.mlmodelc` | **忠实纯净放大**（尊重原画笔触不过度削线，基于 ArtCNN C4F16） | `1280 × 720` | `2560 × 1440` | `luma`: 单通道 FP16 `CVPixelBuffer` | `14 / 14` (100%) | `4.18 ms` | `0.059 / 255` |
| `ArtCNN_1080.mlmodelc` | **忠实纯净放大**（速度极快，1080p 开 48fps 双倍补帧也能全程稳跑 ANE！） | `1920 × 1080` | `3840 × 2160` | `luma`: 单通道 FP16 `CVPixelBuffer` | `14 / 14` (100%) | `9.18 ms` | `0.059 / 255` |

> **小贴士**：`ArtCNN` 只放大最影响清晰度的亮度通道（`Y / Luma`），色彩通道（`UV`）用常规双线性放大即可合成完整 4K 画面，因此在 1080p 48fps 高刷下依然能轻松交给苹果 AI 芯片完成，把显卡功耗降到 `0.04~0.09 W`。

## 2. Swift 调用示例（指定走苹果 AI 芯片）

```swift
import CoreML

let config = MLModelConfiguration()
// 优先调度至 Apple Neural Engine (ANE)，解放显卡 (GPU)
config.computeUnits = .cpuAndNeuralEngine

let modelURL = Bundle.main.url(forResource: "ArtCNN_1080", withExtension: "mlmodelc")!
let model = try await MLModel.load(contentsOf: modelURL, configuration: config)
```

完整的零拷贝 `IOSurface` / `CVPixelBuffer` 实时视频帧接入写法，可直接参考 [`../plugin/mpv-apple-engine/aroha_neural.h`](../plugin/mpv-apple-engine/aroha_neural.h)。

## 3. 想自己重新编译或改其他分辨率？

前往 [`../tools/glsl-to-coreml/`](../tools/glsl-to-coreml/)，一行命令即可从 [`shaders/`](shaders/) 里的原版 MIT `.glsl` 着色器重新导出任意 16:9 分辨率的 Core ML 模型。
