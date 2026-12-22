# 跨设备通用性与移动端（iOS / iPadOS / Android）迁移指南

本仓库中的实测功耗表虽然是在一台无风扇 **M5 MacBook Air** 上采集的，但**整套架构从设计之初就面向通用设备与未来移动端播放器演进**。这篇指南专门说明如何在不同代际的 Mac、**iPhone / iPad 移动端播放器**、**非 16:9 剧场版/老番** 以及 **Android 跨平台播放器** 中直接复用本仓库的成果。

---

## 一、各模块跨平台复用全景表

| 核心模块 | 所在路径 | M1～M5 全系 Mac | iOS / iPadOS / tvOS | Android / Windows / Linux |
|---|---|---|---|---|
| **现成 Core ML 动漫超分模型** | [`models/prebuilt/`](models/prebuilt/) | 原生支持 (`macOS 15+`) | **原生直接可用 (`iOS / tvOS 18+`)** | 可用原版 [`.glsl`](models/shaders/) 跑 Vulkan/OpenGL |
| **GLSL → Core ML 模型转换器** | [`tools/glsl-to-coreml/`](tools/glsl-to-coreml/) | 支持导出 `macOS 14/15+` | **支持 `--target ios17` / `ios18`** | — |
| **零依赖 ANE 实时推理与动态路由层** | [`aroha_neural.h`](plugin/mpv-apple-engine/aroha_neural.h) · [`aroha_sr.h`](plugin/mpv-apple-engine/aroha_sr.h) | 原生支持 | **原生支持（零 `libmpv` 依赖，直接喂 `CVPixelBuffer`）** | — |
| **动画 44% 静帧零重算复用** | 架构通用 / `vo_avfoundation` | 原生支持 | 通用（复用上一帧 `CVPixelBuffer` / Metal 纹理） | **通用**（复用上一帧 Vulkan / GL FBO 纹理） |
| **`16×16` 分块保眨眼动嘴微动检测** | [`survey.cpp`](tools/anime-motion-scanner/survey.cpp) / `vf_vtinterp.m` | 原生 (`ARM NEON`) | **直接编译可用 (`ARM64 NEON`)** | **骁龙 / 天玑 Android NDK 直接编译 (`ARM64 NEON`)** |
| **切镜 5 帧暗场前瞻 & Seek 废帧跳过** | [`PreInterpWorker.swift`](plugin/aroha-video-plugin/PreInterpWorker.swift) / `vf_vtinterp.m` | 原生支持 | Swift / C 代码直接复用 | **算法逻辑 100% 平台无关** |

---

## 二、开发 iOS / iPadOS 移动端动漫播放器怎么直接用？

手机与平板电池容量小、完全无风扇，传统 GPU 跑 `Anime4K` 极易发热降频锁亮度，因此**把超分卸载到 iPhone（A17 Pro 及更新）或 iPad（M1～M4 / A 系列）的 ANE 神经引擎**收益比桌面端更加明显：

1. **模型直接拖进 Xcode**：
   - 仓库 [`models/prebuilt/`](models/prebuilt/) 里的 4 个 `.mlmodelc` 模型内部已是 `ios18` / `tvos18` MLProgram 格式，无需重新转换即可直接在 iOS 18+ 上加载；
   - 如果需要兼容 **iOS 17**，只需运行一行命令重新导出：
     ```bash
     uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' \
       python tools/glsl-to-coreml/export.py --target ios17 --sizes 1280x720 1920x1080 --out ./ios-models
     ```
2. **直接包含零依赖头文件 `aroha_sr.h`**：
   - [`plugin/mpv-apple-engine/aroha_neural.h`](plugin/mpv-apple-engine/aroha_neural.h) 与 [`aroha_sr.h`](plugin/mpv-apple-engine/aroha_sr.h) **不依赖任何 `mpv` 头文件或 AppKit**，仅使用苹果系统自带的 `CoreML`、`CoreVideo`、`Grand Central Dispatch` 与 `<arm_neon.h>`；
   - 支持 **8-bit `NV12` 与 10-bit `P010`（BT.601 / BT.709）** 硬解输出的 `CVPixelBufferRef` 进、2 倍超分后的 `CVPixelBufferRef` 出，可直接送入 iOS 的 `AVSampleBufferDisplayLayer` 或 `CAMetalLayer` 显示！
3. **自动适配不同型号 iPhone / iPad 的算力差异**：
   - 每次选用配方时调用 `aroha_sr_open`，只在首次使用该分辨率和配方时后台加载并预热模型。首次切换到另一种配方也会有预热等待，同分辨率切回时复用已加载的模型。这样可减少两个模型争用 ANE 对热身测速的影响；
   - 调用 `aroha_sr_ready_for_fps(&sr, style, targetFps, active, &pending)` 时，会自动比较**当前设备实测耗时**与**每帧时间预算（`1000 / targetFps`）**——算得过来就用 ANE 省电，算不过来自动通知渲染层回退到轻量着色器，绝不硬撑导致音画不同步。

---

## 三、为什么预置模型是固定尺寸？遇到宽银幕剧场版或 4:3 老番怎么办？

### 1. 底层硬件原因（不是偷懒写死！）
苹果的神经网络引擎（ANE）专用编译器要求卷积输入具有**固定的静态宽高（Static Tensor Shape）**，才能将 `50/50`（`Anime4K`）或 `14/14`（`ArtCNN`）算子 100% 编译进 ANE 硬件执行；一旦改用动态可变宽高（Dynamic Shape），大量边界填充与像素重排（PixelShuffle）算子会从 ANE 退回 CPU/GPU，瞬间失去省电优势。

### 2. 一键扩展任意比例（剧场版 `1920×800` / 4:3 老番 `1440×1080` / 移动端 `960×540`）
我们的导出器 [`tools/glsl-to-coreml/export.py`](tools/glsl-to-coreml/export.py) 和运行时加载器 [`aroha_neural.h`](plugin/mpv-apple-engine/aroha_neural.h) 支持宽高至少 64、宽度为 8 的倍数且高度为偶数的分辨率：

```bash
# 一键生成剧场版宽银幕 (1920x800, 1920x816)、4:3 经典番 (1440x1080) 与移动端 540p (960x540) 的 ANE 模型
uv run --no-project --python 3.12 --with coremltools==9.0 --with 'numpy>=1.26,<2.3' \
  python tools/glsl-to-coreml/export.py --sizes 1920x800 1920x816 1440x1080 960x540
```

- 导出的模型会自动命名为 `<风格>_<宽>x<高>.mlmodelc`（例如 `ArtCNN_1920x800.mlmodelc`），体积每个仅 **50～68 KB**；
- 放进 App 的 `Resources/Neural/`（或 Bundle 根目录）后，`aroha_neural.h` 会**自动按视频实际宽高匹配对应模型**；如果遇到没有预置模型的非常规裁剪尺寸，则自动无感走 GPU GLSL 着色器路径，不影响正常播放。

---

## 四、如果做 Android 或 Windows 播放器，能拿走什么？

即使在没有苹果 Core ML / VideoToolbox 的平台上，本仓库验证过的 **3 项动画领域核心策略** 同样可以直接移植：

1. **同解码缓冲 44.1% 静帧超分复用**：日本二维动画一拍二/一拍三带来平均 44.1% 的静止相邻帧（详见 [`research/data/anime-11-episodes-motion.csv`](research/data/anime-11-episodes-motion.csv)）。只要解码器吐出的是同一参考帧或通过分块检测判定静止，直接复用上一张超分后的 Vulkan / OpenGL FBO 纹理，在移动端和核显轻薄本上都能白省近 40%～46% 的超分 GPU 功耗。
2. **`16×16` 分块微动保护（[`survey.cpp`](tools/anime-motion-scanner/survey.cpp)）**：千万不要用全图平均误差判断静止（会吞掉 `<5%` 面积的角色说话动嘴和眨眼）。`survey.cpp` 里的 `active()` 函数是标准 `arm_neon.h` C++ 实现，放在 Android NDK（arm64-v8a）上零修改即可编译，扫完一帧 1080p 仅需约 `0.7 ms`。
3. **Seek 前置预读帧跳过 & 切镜 5 帧滑动窗口防闪回**：任何接入 RIFE / SVP / 光流补帧的播放器，只要在解码包装层给精确跳转（HR-Seek）目标点之前的预读帧打标跳过补帧，都能获得数倍至十倍的进度条跳转提速。
