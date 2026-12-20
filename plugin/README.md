# Aroha 视频增强热插拔插件与跨平台 Apple 硬件加速层

这个目录放的是装进 **[Aroha 播放器](https://github.com/asashiki/aroha)** 里的生产级代码，分成上下两层。不论你是开发 **macOS 播放器**（如基于 `libmpv` / IINA），还是开发 **iOS / iPadOS / tvOS 原生移动端播放器**，都可以直接按层拆取使用（详见 [`../PORTING.md`](../PORTING.md)）：

## 1. 上层：Aroha 热插拔 Swift 插件（[`aroha-video-plugin/`](aroha-video-plugin/)）

本目录的 Swift 画质插件与 Aroha 2.0.2 使用同一套实时补帧与同步保护策略。播放器打包时使用主仓库中的代码，独立目录保留自己的界面布局。

- `QualityViews.swift` 提供画质、滤镜和补帧设置。调试面板显示滤镜帧率估算、音画偏差、迟帧和丢帧计数。滤镜帧率无法证明屏幕实际呈现的帧数。
- `QualityRecipes.swift` 和 `QualityPlugin.swift` 根据片源选择画质配方，按作品保存偏好。临时降档不会改写这些偏好。
- `PreInterpPlugin.swift` / `PreInterpStore.swift` / `PreInterpWorker.swift`：后台离线高精度 60fps 预补帧引擎，包含**切镜 `.random` 清记忆、暗场 5 帧前瞻切镜检测、换镜黑帧亮度守门员（`plausibleGroup`）**三道防线。
- `PreInterpRegression.swift`：独立可运行的回归自检套件（核验切镜防闪回、黑帧拦截与 48kHz 音频采样点 `[0, 0]` 零漂移）。

### 实时补帧与同步保护

“跟随屏幕”把屏幕刷新率作为上限。加速播放时，插件先将刷新率除以播放倍速，再判断低延迟双倍补帧是否适用。以 60 Hz 屏幕上的 24 fps 片源为例，常速优先选择 48 fps，1.5× 下双倍补帧需要每秒处理 72 帧，超出屏幕上限，因此使用原帧。4K、HDR 和已离线预补帧的片源跳过实时补帧。

插件每秒采样一次。连续两次出现单秒丢帧至少 3 帧、迟帧至少 4 帧或音画偏差超过 120 ms，就尝试降低一个档位。先减少补帧，再按需暂时关闭着色器。暂停、跳转和计数器重置会清除此前的采样基线。连续稳定 20 秒后先恢复一级，后续恢复等待逐步延长到 120 秒。关闭调试面板不影响这套保护。

## 2. 下层：跨 Apple 平台 ANE 推理核心与 `libmpv` 补丁（[`mpv-apple-engine/`](mpv-apple-engine/)）

- **`aroha_neural.h` & `aroha_sr.h`（零 `mpv` 依赖，同时支持 `macOS 14+` / `iOS 17+` / `tvOS 17+`）**：
  - 零拷贝 `CVPixelBuffer`（8-bit `NV12` / 10-bit `P010`，BT.601 & BT.709）Core ML ANE 二次元超分推理层；
  - 支持自动匹配任意 `<风格>_<宽>x<高>.mlmodelc` 与标准 16:9 `<风格>_<高>.mlmodelc` 模型；
  - **内置设备自标定耗时探针（`aroha_neural_fits_fps` / `aroha_sr_ready_for_fps`）**：后台热身时自动实测当前设备的真实 ANE 单帧推理耗时，动态对比 `1000 / 目标帧率` 预算决定走 ANE 还是回退 GPU，天然适配从老款 M1、iPhone/iPad 到顶配 Mac 的算力差异。
- **`vf_vtinterp.m` & `patches/9001-aroha-vf-vtinterp.patch`**：
  - 苹果原生硬件实时补帧滤镜。修复 MKV `41/42 ms` 整数时间戳导致低延迟硬件 **0% 命中**的痛点（显式 `cadence=2` + 9 位小数 NTSC 时钟网格锁定，提速 3.1 倍）；内置 `0.67 ms` `16×16` 分块保微动静帧检测；识别精确跳转前的 `seek_preroll` 隐藏废帧直接跳过补帧（跳转响应快 10.9 倍）。
- **`patches/9002-aroha-reuse-artcnn.patch`**：
  - 解封全部 22 款内置静态着色器及 8-bit `NV12` / 10-bit `P010` 片源的**同一解码缓冲静帧零重算复用**，并将设备自标定 ANE 路由器接入 `vo_avfoundation`。
