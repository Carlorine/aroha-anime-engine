# Aroha 视频增强热插拔插件与 `libmpv` 苹果硬件底层补丁

这个目录放的是真正装进 **[Aroha 播放器](https://github.com/asashiki/aroha)** 里的生产级代码，分成上下两层，其他基于 `libmpv` 开发 macOS 播放器（如 IINA 派生版或自研播放器）的开发者也可以直接参考或移植：

## 1. 上层：Aroha 热插拔 Swift 插件（[`aroha-video-plugin/`](aroha-video-plugin/)）

负责产品交互、配方管理、离线 60fps 预补帧工作流以及不卡顿的过载保护：

- `QualityViews.swift`：化繁为简的中文画质与流畅度设置面板（右上角实时展示当前是 `ANE 神经引擎` 还是 `GPU 加速` 在工作）。
- `QualityRecipes.swift` & `QualityPlugin.swift`：视觉风格配方映射、按剧集记忆，以及**废除了播放中途现场编译滤镜阻塞**的平滑过载降档保护（切档最慢单帧从 `999 ms` 降至 `31~76 ms`）。
- `PreInterpPlugin.swift` / `PreInterpStore.swift` / `PreInterpWorker.swift`：后台离线高精度 60fps 预补帧引擎，包含**切镜 `.random` 清记忆、暗场 5 帧前瞻切镜检测、换镜黑帧亮度守门员（`plausibleGroup`）**三道防线。
- `PreInterpRegression.swift`：独立可运行的回归自检套件（核验切镜防闪回、黑帧拦截与 48kHz 音频采样点 `[0, 0]` 零漂移）。

## 2. 下层：`libmpv` 苹果原生硬件加速与智能路由引擎（[`mpv-apple-engine/`](mpv-apple-engine/)）

作用于 `mpv` 的 `AVFoundation` 输出层与 `VideoToolbox` 滤镜层：

- `vf_vtinterp.m`：苹果原生硬件实时补帧滤镜。修复了 MKV `41/42 ms` 整数时间戳导致低延迟硬件 **0% 命中**的陈年痛点（显式 `cadence=2` + 9 位小数 NTSC 时钟网格锁定，提速 3.1 倍）；内置 `0.67 ms` `16×16` 分块保微动静帧检测；识别精确跳转前的 `seek_preroll` 隐藏废帧直接跳过补帧（跳转响应快 10.9 倍）。
- `aroha_neural.h`：零拷贝 `IOSurface` / `CVPixelBuffer` Core ML ANE 二次元超分推理桥接层（同时支持双通道 RGB `M5` 与单通道亮度 `ArtCNN`）。
- `aroha_sr.h` & `patches/9002-aroha-reuse-artcnn.patch`：解封全部 22 款内置静态着色器及 8-bit `NV12` / 10-bit `P010` 片源的**同一解码缓冲静帧零重算复用**，并实现**按每帧时间预算自动分流 ANE 与 GPU 的智能路由器**。
- `patches/9001-aroha-vf-vtinterp.patch`：将 `vf_vtinterp`、解码器 `seek_preroll` 标记接入 `mpv` 构建系统的完整补丁。
