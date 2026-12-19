import Foundation
import ArohaCore

// Pure logic of the 画质增强 plugin (ported from v1 `ArohaQuality.swift` + the decision half of `ArohaPlayback.apply`).
// Nothing here touches mpv or UI, so it can be checked in isolation (`QualitySelfCheck.run()` in DEBUG builds).

/// A clarity recipe: bundled shaders applied in order.
/// Note: Super-resolution output dimensions and display refresh matching are completely dynamic and screen-independent.
/// `cost` is solely a normalized relative GPU shader weight (baseline `C = 1.0` = 8-core Apple Silicon GPU) used by
/// `QualityBudget` for HUD load telemetry and the `>1×` fast-forward playback speed guard.
/// Recipe id `"m5"` denotes Aroha's 5th-gen `Anime4K Medium` (`Restore_CNN_M + Upscale_CNN_x2_M`) preset, not a chip generation.
struct QualityRecipe: Equatable, Sendable {
    let id: String
    let label: String
    /// Files under the bundled `shaders` folder, in order.
    let shaders: [String]
    let cost: Double
    let note: String
}

enum QualityRecipes {
    private static let a = "anime4k/Anime4K_"

    static let baseCost = 3.6

    // No Anime4K_Clamp_Highlights: under vo_avfoundation its STATSMAX lands misaligned with the PREKERNEL pass, and the
    // clamp then subtracts a dark neighbour's luma from bright skin in linear light (blue hits 0: yellow patches at edges).
    static let all: [QualityRecipe] = [
        QualityRecipe(id: "base", label: "原画", shaders: [], cost: baseCost, note: "不加载超分与修复滤镜"),
        QualityRecipe(id: "restore-s", label: "老片柔化", shaders: [a + "Restore_CNN_Soft_S.glsl", a + "Upscale_CNN_x2_S.glsl"],
                      cost: 7.0, note: "480p / 老番去噪柔化"),
        QualityRecipe(id: "m5", label: "动漫修复", shaders: [a + "Restore_CNN_M.glsl", a + "Upscale_CNN_x2_M.glsl"],
                      cost: 12.6, note: "720p / 1080p 去压缩与拉线"),
        QualityRecipe(id: "artcnn", label: "纯净放大", shaders: ["artcnn/ArtCNN_C4F16.glsl"],
                      cost: 13.8, note: "高码率蓝光锐利放大不改色"),
    ]

    static func named(_ id: String) -> QualityRecipe? {
        if let exact = all.first(where: { $0.id == id }) { return exact }
        // Legacy low-res tiers migrate to 动漫修复.
        if id == "restore-l" || id == "restore-vl" { return all.first { $0.id == "m5" } }
        return nil
    }

    static var base: QualityRecipe { all[0] }
}

/// A look applied after the clarity recipe. `style` filters repaint the picture and only show while 更多滤镜 is on.
struct QualityFilter: Equatable, Sendable {
    let id: String
    let label: String
    let note: String
    /// File under the bundled `shaders` folder; nil for none.
    let shader: String?
    let style: Bool
}

enum QualityFilters {
    private static let f = "aroha-filters/Aroha_"

    static let all: [QualityFilter] = [
        QualityFilter(id: "none", label: "默认", note: "不加滤镜", shader: nil, style: false),
        QualityFilter(id: "vivid", label: "鲜明", note: "轻微对比与自然饱和", shader: f + "Vivid.glsl", style: false),
        QualityFilter(id: "warm", label: "暖调胶片", note: "偏暖、黑位微抬", shader: f + "Warm.glsl", style: false),
        QualityFilter(id: "cool", label: "清透冷调", note: "偏冷、通透", shader: f + "Cool.glsl", style: false),
        QualityFilter(id: "mono", label: "黑白", note: "只留明暗", shader: f + "Mono.glsl", style: false),
        QualityFilter(id: "oil", label: "油画", note: "笔触化 · 吃 GPU", shader: f + "OilPaint.glsl", style: true),
        QualityFilter(id: "cel", label: "赛璐璐", note: "色阶分层 + 描边", shader: f + "Cel.glsl", style: true),
    ]

    static func named(_ id: String) -> QualityFilter? { all.first { $0.id == id } }
    static func visible(styleOn: Bool) -> [QualityFilter] { all.filter { !$0.style || styleOn } }
}

/// Facts about the open file the classifier and budget use.
struct QualitySource: Equatable, Sendable {
    var width: Int
    var height: Int
    var fps: Double
    var codec: String
    var bitrateKbps: Double?
    var hdr: Bool

    var is4KOrLarger: Bool { width >= 3200 || height >= 2000 }
    var isAbove1080p: Bool { width > 1920 || height > 1080 }
    var pixelRatio: Double { Double(width * height) / (1920.0 * 1080.0) }
}

/// Pure lookup table for `自动`: zero hidden budget overrides.
enum QualityClassifier {
    struct Result: Equatable, Sendable { var category: String; var preferred: String }

    static func classify(_ s: QualitySource) -> Result {
        if s.is4KOrLarger || s.hdr { return Result(category: s.hdr ? "HDR 原片" : "4K 原片", preferred: "base") }
        let aspect = s.height > 0 ? Double(s.width) / Double(s.height) : 1.78
        if s.height <= 576 || abs(aspect - 4.0 / 3.0) < 0.08 { return Result(category: "老片 / SD", preferred: "restore-s") }
        if s.height <= 800 { return Result(category: "\(s.height)p", preferred: "m5") }
        let efficient = ["hevc", "h265", "av1", "vp9"].contains { s.codec.lowercased().contains($0) }
        if let b = s.bitrateKbps, b >= (efficient ? 5000 : 8000) { return Result(category: "1080p 高码率", preferred: "artcnn") }
        return Result(category: s.bitrateKbps == nil ? "1080p" : "1080p 网络源", preferred: "m5")
    }

    static func pick(_ s: QualitySource) -> (recipe: QualityRecipe, reason: String) {
        let c = classify(s)
        return (QualityRecipes.named(c.preferred) ?? QualityRecipes.named("m5")!, c.category)
    }
}

/// GPU utilisation estimate. Telemetry for the HUD, plus the speed guard (pause a recipe the GPU can't keep up with).
struct QualityBudget: Sendable {
    var C = 1.0
    var theta = 0.82
    var interpCost = 3.0
    var frcInterpCost = 11.5

    static func isLowLatency(source: QualitySource, outFps: Double?) -> Bool {
        guard let outFps, source.fps > 0, !source.hdr, !source.isAbove1080p else { return false }
        let ratio = outFps / source.fps
        return abs(ratio - 2.0) < 0.02 || abs(ratio - 4.0) < 0.02
    }

    func shaderCost(_ r: QualityRecipe, _ s: QualitySource) -> Double {
        if s.is4KOrLarger { return QualityRecipes.baseCost }
        return QualityRecipes.baseCost + max(0, r.cost - QualityRecipes.baseCost) * min(1.0, s.pixelRatio)
    }

    func utilization(_ r: QualityRecipe, _ s: QualitySource, outFps: Double?) -> Double {
        let fps = s.fps > 0 ? s.fps : 23.976
        let fout = outFps ?? fps
        let synth = max(0, fout - fps)
        let perSynth = Self.isLowLatency(source: s, outFps: outFps) ? interpCost : frcInterpCost
        return (shaderCost(r, s) * fout + perSynth * synth) / (1000 * C * theta)
    }
}

/// What the user chose (per show or global) plus transient toggles.
struct QualityChoices: Equatable, Sendable {
    var tier = "auto"
    var interp = true
    var toDisplay = false
    var compare = false
    /// The active filter's shader (already resolved against 更多滤镜 / compare).
    var filterShader: String?
}

/// The decision for one source: which recipe/shaders, whether to interpolate and to what, and the notes shown.
struct QualityPlan: Equatable, Sendable {
    var recipe: QualityRecipe?
    var reason = ""
    /// Relative shader files (recipe + filter), in order.
    var shaders: [String] = []
    /// Interpolation output fps (vtinterp), nil = off.
    var target: Double?
    var note = ""
    var speedBypassNote = ""
    var load = 0.0

    /// v1 `ArohaPlayback.apply`, minus mpv: faithful recipe (lookup table for 自动), VideoToolbox interpolation with the
    /// 4K/HDR, already-at-refresh and high-fps guards, and the speed guard that pauses a recipe the GPU can't sustain.
    static func make(source: QualitySource, choices c: QualityChoices, displayFps display: Double, speed: Double,
                     preInterpolated: Bool, budget: QualityBudget = .init()) -> QualityPlan {
        var plan = QualityPlan()
        if preInterpolated {
            plan.note = "离线预补帧 · 已启用"
        } else if c.compare {
            plan.note = "原画对比"
        } else if !c.interp {
            plan.note = "原帧输出"
        } else if source.isAbove1080p || source.hdr {
            plan.note = "4K / HDR 片源暂不支持实时补帧"
        } else if source.fps * 1.05 >= display {
            plan.note = "片源帧率已达屏幕刷新率"
        } else if c.toDisplay {
            plan.target = display
            plan.note = String(format: "跟随屏幕 %.0f → %.0f fps", source.fps, display)
        } else if source.fps > 31 {
            plan.note = "高帧率片源，不再翻倍"
        } else {
            plan.target = source.fps * 2
            plan.note = String(format: "2× 流畅 %.0f → %.0f fps", source.fps, source.fps * 2)
        }

        var recipe: QualityRecipe
        if c.compare {
            recipe = QualityRecipes.base
        } else if c.tier == "auto" {
            let pick = QualityClassifier.pick(source)
            recipe = pick.recipe
            plan.reason = pick.reason
        } else {
            recipe = QualityRecipes.named(c.tier) ?? QualityRecipes.base
            plan.reason = "手动"
        }
        // Above 1× the shaders render speed × fps frames a second. A recipe that can't keep up makes the picture trail
        // the sound (frames enqueued past their display time, then dropped), worst right after a seek; pause it until
        // the speed comes back down.
        if speed > 1.01, !c.compare, !recipe.shaders.isEmpty {
            let renderFps = (plan.target ?? (source.fps > 0 ? source.fps : 23.976)) * speed
            let load = budget.shaderCost(recipe, source) * renderFps / (1000 * budget.C * budget.theta)
            if load > 1 {
                plan.speedBypassNote = String(format: "%g× 倍速下每秒需渲染 %.0f 帧，「%@」跟不上会导致音画不同步，已暂停清晰度增强；回到 1× 自动恢复。",
                                              speed, renderFps, recipe.label)
                recipe = QualityRecipes.base
            }
        }
        plan.recipe = recipe
        plan.shaders = c.compare ? [] : recipe.shaders + (c.filterShader.map { [$0] } ?? [])
        plan.load = budget.utilization(recipe, source, outFps: plan.target)
        return plan
    }
}

/// Where the bundled shaders live: the app bundle's `shaders` folder, else `~/Library/Application Support/Aroha/shaders`.
enum QualityShaders {
    static var root: URL? {
        if let url = Bundle.main.url(forResource: "shaders", withExtension: nil) { return url }
        let fallback = ArohaPaths.appSupport.appendingPathComponent("shaders", isDirectory: true)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    /// Absolute paths of the files that exist.
    static func paths(_ files: [String]) -> [String] {
        guard let root, !files.isEmpty else { return [] }
        return files.map { root.appendingPathComponent($0).path }.filter { FileManager.default.fileExists(atPath: $0) }
    }
}

#if DEBUG
/// Quick checks of the pure logic. Call `QualitySelfCheck.run()` from a debug entry point; returns failures (empty = ok).
enum QualitySelfCheck {
    static func run() -> [String] {
        var fails: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { fails.append(what) } }
        func src(_ w: Int, _ h: Int, fps: Double = 23.976, codec: String = "h264", kbps: Double? = nil, hdr: Bool = false) -> QualitySource {
            QualitySource(width: w, height: h, fps: fps, codec: codec, bitrateKbps: kbps, hdr: hdr)
        }
        // Classifier
        expect(QualityClassifier.classify(src(3840, 2160)).preferred == "base", "4K → base")
        expect(QualityClassifier.classify(src(1920, 1080, hdr: true)).preferred == "base", "HDR → base")
        expect(QualityClassifier.classify(src(720, 480)).preferred == "restore-s", "480p → restore-s")
        expect(QualityClassifier.classify(src(1440, 1080)).preferred == "restore-s", "4:3 → restore-s")
        expect(QualityClassifier.classify(src(1280, 720)).preferred == "m5", "720p → m5")
        expect(QualityClassifier.classify(src(1920, 1080)).preferred == "m5", "1080p unknown bitrate → m5")
        expect(QualityClassifier.classify(src(1920, 1080, kbps: 9000)).preferred == "artcnn", "1080p h264 9 Mbps → artcnn")
        expect(QualityClassifier.classify(src(1920, 1080, kbps: 6000)).preferred == "m5", "1080p h264 6 Mbps → m5")
        expect(QualityClassifier.classify(src(1920, 1080, codec: "hevc", kbps: 6000)).preferred == "artcnn", "1080p hevc 6 Mbps → artcnn")
        // Interpolation guards
        let auto = QualityChoices()
        let p1 = QualityPlan.make(source: src(1920, 1080), choices: auto, displayFps: 120, speed: 1, preInterpolated: false)
        expect(p1.target.map { abs($0 - 47.952) < 0.01 } == true, "1080p24 → 2× 48")
        expect(p1.recipe?.id == "m5" && p1.shaders.count == 2, "1080p auto → m5 shaders")
        var disp = auto; disp.toDisplay = true
        expect(QualityPlan.make(source: src(1920, 1080), choices: disp, displayFps: 120, speed: 1, preInterpolated: false).target == 120, "follow display → 120")
        expect(QualityPlan.make(source: src(3840, 2160), choices: auto, displayFps: 120, speed: 1, preInterpolated: false).target == nil, "4K → no interp")
        expect(QualityPlan.make(source: src(1920, 1080, hdr: true), choices: auto, displayFps: 120, speed: 1, preInterpolated: false).target == nil, "HDR → no interp")
        expect(QualityPlan.make(source: src(1920, 1080, fps: 60), choices: auto, displayFps: 60, speed: 1, preInterpolated: false).target == nil, "60fps on 60Hz → none")
        expect(QualityPlan.make(source: src(1920, 1080, fps: 50), choices: auto, displayFps: 120, speed: 1, preInterpolated: false).target == nil, "50fps → no doubling")
        expect(QualityPlan.make(source: src(1920, 1080), choices: auto, displayFps: 120, speed: 1, preInterpolated: true).target == nil, "pre-interpolated → none")
        // Speed guard: 1080p m5 + 2× interp at 2× speed = 12.6 ms × 96 fps ≈ 1.47 > 1 → bypass; at 1× ≈ 0.74 → keep.
        let fast = QualityPlan.make(source: src(1920, 1080), choices: auto, displayFps: 120, speed: 2, preInterpolated: false)
        expect(fast.recipe?.id == "base" && fast.shaders.isEmpty && !fast.speedBypassNote.isEmpty, "2× speed pauses m5")
        let slow = QualityPlan.make(source: src(1280, 720), choices: auto, displayFps: 60, speed: 1.25, preInterpolated: false)
        expect(slow.recipe?.id == "m5", "720p at 1.25× keeps m5")
        // Compare → nothing
        var cmp = auto; cmp.compare = true; cmp.filterShader = "x.glsl"
        let pc = QualityPlan.make(source: src(1920, 1080), choices: cmp, displayFps: 120, speed: 1, preInterpolated: false)
        expect(pc.shaders.isEmpty && pc.target == nil, "compare → untouched")
        // Filter appended after recipe
        var filt = auto; filt.tier = "base"; filt.filterShader = "aroha-filters/Aroha_Warm.glsl"
        expect(QualityPlan.make(source: src(1920, 1080), choices: filt, displayFps: 60, speed: 1, preInterpolated: false).shaders == ["aroha-filters/Aroha_Warm.glsl"], "filter only")
        // Budget
        let b = QualityBudget()
        expect(abs(b.utilization(QualityRecipes.named("m5")!, src(1920, 1080), outFps: 47.952) - 0.8245) < 0.005, "budget 1080p m5 2×")
        expect(QualityRecipes.named("restore-vl")?.id == "m5", "legacy tier migrates")
        return fails
    }
}
#endif
