# 第三方开源致谢与协议说明 (Third-Party Notices)

本仓库中的原创工具链（`tools/`）、Aroha 插件源码（`plugin/aroha-video-plugin/`）及评测报告（`research/`）采用 [MIT License](LICENSE) 开源。涉及的上游项目与补丁遵循各自原有的开源许可：

## 1. Anime4K (`MIT License`)
- **上游仓库**：`https://github.com/bloc97/Anime4K`
- **版权归属**：`Copyright (c) 2019-2021 bloc97`
- **对应文件**：
  - `models/shaders/anime4k/Anime4K_Restore_CNN_M.glsl`
  - `models/shaders/anime4k/Anime4K_Upscale_CNN_x2_M.glsl`
  - `models/prebuilt/M5_720.mlmodelc`、`models/prebuilt/M5_1080.mlmodelc`（由上述 MIT 着色器直接提取权重编译，元数据内保留原始版权声明）

## 2. ArtCNN (`MIT License`)
- **上游仓库**：`https://github.com/Artoriuz/ArtCNN`
- **版权归属**：`Copyright (c) 2024 Joao Chrisostomo, Kacper Michajłow`
- **对应文件**：
  - `models/shaders/artcnn/ArtCNN_C4F16.glsl`
  - `models/prebuilt/ArtCNN_720.mlmodelc`、`models/prebuilt/ArtCNN_1080.mlmodelc`（由上述 MIT 着色器直接提取权重编译，元数据内保留原始版权声明）

## 3. mpv 补丁 (`LGPL-2.1-or-later`)
- **上游仓库**：`https://github.com/mpv-player/mpv`
- **对应文件**：`plugin/mpv-apple-engine/patches/9001-aroha-vf-vtinterp.patch` 与 `9002-aroha-reuse-artcnn.patch`
- **协议说明**：这两份补丁作用于 `libmpv` 源码树，修改部分随上游 `mpv` 遵循 `LGPL-2.1-or-later` 协议。
