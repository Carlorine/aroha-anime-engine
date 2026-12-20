import SwiftUI
import ArohaCore
import ArohaDesign
import ArohaPlayer
import ArohaPluginSDK

// MARK: - Control bar button + popover

/// The control bar's quality & VideoToolbox interpolation button, opening the dark frosted popover.
struct QualityButton: View {
    let state: QualityState
    let player: PlayerModel
    @State private var open = false
    @State private var hovering = false

    var body: some View {
        let highlighted = open || state.compare
        Button { open.toggle() } label: {
            Text(state.compare ? "原画" : "画质")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(highlighted ? Theme.accent : .white.opacity(hovering ? 1 : 0.88))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(
                    highlighted ? Theme.accentSoft : (hovering ? Color.white.opacity(0.10) : .clear),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(highlighted ? Theme.accentBorder : .clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("画质：\(state.qualityPillLabel)")
        .accessibilityIdentifier("aroha.quality")
        .popover(isPresented: $open, arrowEdge: .top) {
            QualityPopover(state: state)
                .frostedPanel(cornerRadius: 16)
                .onChange(of: state.debugHud) { open = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("aroha.player.dismissIdlePopovers"))) { _ in
            open = false
        }
        .onChange(of: open) { _, isOpen in player.holdControls("aroha.quality.panel", isOpen) }
        .onDisappear { player.holdControls("aroha.quality.panel", false) }
    }
}

private struct QualityCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct QualityPopover: View {
    @Bindable var state: QualityState

    private var isAbove1080pOrHDR: Bool { state.source.map { $0.isAbove1080p || $0.hdr } ?? false }
    private var interpDisabled: Bool { isAbove1080pOrHDR || state.isPreInterpolated }
    private var moreFilters: Bool { QualityState.moreFiltersOn }

    private var statusTag: String {
        if state.compare { return "原画对比中" }
        if state.isPreInterpolated { return "离线预补帧 · 已启用" }
        if state.tier == "auto", let s = state.source, s.isAbove1080p || s.hdr { return "原画直通" }
        if state.hasShowOverride { return "已记住本番" }
        return state.tier == "auto" ? "自动推荐" : "手动配方"
    }

    private var sourceFpsLabel: String { "\(Int((state.source?.fps ?? 23.976).rounded()))fps" }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Text("画质与流畅度").font(.system(size: 13.5, weight: .semibold))
                Spacer()
                if state.hasShowOverride {
                    Button("恢复全局") { state.resetShowOverride() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.62))
                }
                Text(statusTag)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }

            Text(state.liveExplanation)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.86))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                sectionTitle("滤镜")
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(QualityFilters.visible(styleOn: moreFilters), id: \.id) { f in
                        let selected = (state.activeFilter?.id ?? "none") == f.id && !state.compare
                        choiceCard(title: f.label, note: f.note, selected: selected, compact: true) {
                            withAnimation(.easeOut(duration: 0.14)) {
                                state.compare = false
                                state.filter = f.id
                            }
                        }
                        .help(f.note)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                sectionTitle("清晰度")
                recipeCard(id: "auto", name: "自动（推荐）", desc: "按片源分辨率与码率匹配配方")
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    ForEach(QualityRecipes.all, id: \.id) { recipeCard(id: $0.id, name: $0.label, desc: $0.note) }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    sectionTitle("流畅度")
                    Spacer()
                    if state.isPreInterpolated {
                        Text("离线预补帧 · 已启用").font(.system(size: 11)).foregroundStyle(.white.opacity(0.75))
                    } else if isAbove1080pOrHDR {
                        Text("4K / HDR 暂不支持实时补帧").font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                    }
                }
                interpRow(0, title: "关闭（原帧 \(sourceFpsLabel)）", subtitle: "原生帧率直通", disabled: state.isPreInterpolated)
                interpRow(1, title: "双倍流畅", subtitle: "优先使用低延迟双倍补帧", disabled: interpDisabled)
                interpRow(2, title: "跟随屏幕", subtitle: "依当前倍速、刷新率与播放负载调整补帧", disabled: interpDisabled)
            }

            Rectangle().fill(Color.white.opacity(0.09)).frame(height: 1)

            HStack {
                Toggle("原画对比 (C)", isOn: $state.compare)
                    .toggleStyle(.checkbox)
                    .tint(Theme.accent)
                    .font(.system(size: 12))
                Spacer()
                Toggle("调试 HUD", isOn: $state.debugHud)
                    .toggleStyle(.checkbox)
                    .tint(Theme.accent)
                    .font(.system(size: 12))
            }
        }
        .foregroundStyle(.white)
        .tint(Theme.accent)
        .padding(14)
        .frame(width: 372)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.6))
    }

    private func recipeCard(id: String, name: String, desc: String) -> some View {
        choiceCard(title: name, note: desc, selected: state.tier == id && !state.compare, compact: false) {
            withAnimation(.easeOut(duration: 0.14)) {
                state.compare = false
                state.tier = id
            }
        }
    }

    private func choiceCard(title: String, note: String, selected: Bool, compact: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: compact ? 1.5 : 2) {
                    Text(title)
                        .font(.system(size: compact ? 12 : 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(note)
                        .font(.system(size: compact ? 10.5 : 11))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if selected && !compact {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, compact ? 9 : 10)
            .padding(.vertical, compact ? 6 : 8)
            .background(selected ? Theme.accentSoft : Color.white.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous)
                .strokeBorder(selected ? Theme.accentBorder : Color.white.opacity(0.10), lineWidth: selected ? 1 : 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(QualityCardButtonStyle())
    }

    private func interpRow(_ mode: Int, title: String, subtitle: String, disabled: Bool) -> some View {
        let active = !disabled && state.interpMode == mode && !state.compare
        return Button {
            guard !disabled else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                state.compare = false
                state.setInterpMode(mode)
            }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer(minLength: 6)
                if active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(active ? Theme.accentSoft : Color.white.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(active ? Theme.accentBorder : Color.white.opacity(0.10), lineWidth: active ? 1 : 0.75))
            .opacity(disabled ? 0.42 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(QualityCardButtonStyle())
        .disabled(disabled)
    }
}

// MARK: - A/B Compare Overlay

/// Persistent sleek top-center capsule while A/B original-picture compare (`C`) is active.
struct QualityCompareOverlay: View {
    let state: QualityState
    let player: PlayerModel

    var body: some View {
        if state.compare && player.isActive {
            VStack {
                HStack(spacing: 7) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.accent)
                    Text("原画对比中 · 按 C 恢复")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .frostedPanel(cornerRadius: 999)
                .padding(.top, 60)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityIdentifier("aroha.quality.compareBanner")
        }
    }
}

// MARK: - Debug HUD

/// Render-chain telemetry read from mpv once a second, only while the HUD is shown.
struct QualityStats: Equatable, Sendable {
    var delayed10s = 0
    var dropped10s = 0
    var totalDropped = 0
    var actualFps: Double = 0
    var interpMs: Double = 0
    var interpMode = ""
    var synthesized = 0
    var vo = ""
    var hwdec = ""
    var thermal: ProcessInfo.ThermalState = .nominal

    var thermalLabel: String {
        switch thermal {
        case .nominal: "nominal · 正常"
        case .fair: "fair · 温热"
        case .serious: "serious · 降频"
        case .critical: "critical · 过热"
        @unknown default: "unknown"
        }
    }
}

/// Render-chain debug HUD anchored at topTrailing with safe top clearance below PlayerTopBar.
struct QualityHud: View {
    let state: QualityState
    let player: PlayerModel
    @State private var stats = QualityStats()
    @State private var history: [(t: Double, delayed: Int, dropped: Int)] = []

    private var vtSummary: String {
        if state.compare { return "旁路（原画对比）" }
        if state.isPreInterpolated { return "离线预补帧 · 已启用" }
        if state.interpUnavailable { return "补帧不可用 · 原帧" }
        let s = stats
        let modeName: String = switch s.interpMode {
        case "ll": "VTLowLatency"
        case "frc": "VTFrameRateConversion"
        case "off": "已关闭"
        case "idle": "待机"
        default: state.interpTarget != nil ? "准备中" : "关闭"
        }
        let targetStr = state.interpTarget.map { String(format: "→ %.0f fps", $0) } ?? state.source.map { String(format: "%.2f fps", $0.fps) } ?? ""
        let actualStr = s.actualFps > 1 ? String(format: " · 滤镜估算 %.1f fps", s.actualFps) : ""
        let msStr = s.interpMs > 0.01 ? String(format: " · %.1f ms/对", s.interpMs) : ""
        let synthStr = s.synthesized > 0 ? " · 合成 \(s.synthesized)" : ""
        if state.interpTarget == nil && s.interpMode.isEmpty { return "\(state.interpNote)\(actualStr)" }
        return "\(modeName) \(targetStr)\(actualStr)\(msStr)\(synthStr)"
    }

    var body: some View {
        if state.debugHud && player.isActive {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Aroha 渲染链路监测")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    Spacer(minLength: 8)
                    Text(stats.thermalLabel)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                }
                Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
                if let s = state.source {
                    line("片源", String(format: "%d×%d · %.3f fps · %@%@%@", s.width, s.height, s.fps, s.codec,
                                         s.bitrateKbps.map { String(format: " · %.1f Mbps", $0 / 1000) } ?? "", s.hdr ? " · HDR" : ""))
                }
                line("画质链", state.tierLabel + (state.recipeReason.isEmpty ? "" : "（\(state.recipeReason)）") + " · \(state.shaderPasses) Pass")
                line("补帧", (state.protecting ? "同步保护 · " : "") + vtSummary)
                line("音画偏差", String(format: "%+.0f ms", player.stats.avsync * 1000))
                line("丢帧", "10 秒内迟到 \(stats.delayed10s) · 丢帧 \(stats.dropped10s) · 累计丢帧 \(stats.totalDropped)")
                line("渲染", "\(stats.vo.isEmpty ? "-" : stats.vo) · hwdec: \(stats.hwdec.isEmpty ? "sw" : stats.hwdec) · 屏幕 \(String(format: "%.0f Hz", state.displayFps))")
                line("GPU 预测", String(format: "%.0f%%（参考估算）", state.predictedLoad * 100))
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minWidth: 300, maxWidth: 440, alignment: .leading)
            .frostedPanel(cornerRadius: 12)
            .allowsHitTesting(false)
            .accessibilityIdentifier("aroha.hud")
            .padding(.top, 64)
            .padding(.trailing, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .task { await poll() }
        }
    }

    private func line(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(k).foregroundStyle(.white.opacity(0.55)).frame(width: 56, alignment: .leading)
            Text(v).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Runs only while the HUD is on screen (the view's task is cancelled when it goes away).
    private func poll() async {
        while !Task.isCancelled {
            func int(_ name: String) async -> Int? { Int(await player.property(name) ?? "") }
            func dbl(_ name: String) async -> Double? { Double(await player.property(name) ?? "") }
            let delayed = await int("vo-delayed-frame-count") ?? 0
            let dropped = await int("frame-drop-count") ?? 0
            let now = ProcessInfo.processInfo.systemUptime
            if !player.isPaused { history.append((now, delayed, dropped)) }
            history.removeAll { now - $0.t > 10 }
            var s = QualityStats()
            if let first = history.first {
                s.delayed10s = max(0, delayed - first.delayed)
                s.dropped10s = max(0, dropped - first.dropped)
            }
            s.totalDropped = dropped
            if state.interpTarget != nil {
                s.interpMs = await dbl("vf-metadata/interp/aroha-ms") ?? 0
                s.interpMode = await player.property("vf-metadata/interp/aroha-mode") ?? ""
                s.synthesized = await int("vf-metadata/interp/aroha-synth") ?? 0
            }
            s.actualFps = await dbl("estimated-vf-fps") ?? player.stats.estimatedVFFPS
            s.vo = await player.property("current-vo") ?? ""
            s.hwdec = await player.property("hwdec-current") ?? (player.video.hwdec ?? "")
            s.thermal = ProcessInfo.processInfo.thermalState
            stats = s
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

// MARK: - Modules centre config

/// Global defaults of 画质增强. Works whether or not the plugin is on.
struct QualityConfigView: View {
    private var settings: PluginSettings { QualityState.settings }

    var body: some View {
        let _ = PluginHost.shared.settingsVersion
        VStack(alignment: .leading, spacing: 14) {
            VideoConfigCard(title: "画面增强与补帧", note: "按片源、播放速度和刷新率调整补帧。4K 和 HDR 片源不启用实时补帧。") {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("默认画面配方").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondaryText)
                        Picker("", selection: Binding(get: { QualityState.globalTier }, set: { setGlobal("tier", $0) })) {
                            Text("自动（推荐）").tag("auto")
                            ForEach(QualityRecipes.all, id: \.id) { Text($0.label).tag($0.id) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("VideoToolbox 补帧").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondaryText)
                        Picker("", selection: Binding(
                            get: { !QualityState.globalInterp ? 0 : QualityState.globalToDisplay ? 2 : 1 },
                            set: { mode in
                                settings.set("interpDisplay", mode == 2)
                                setGlobal("interp", mode != 0)
                            })) {
                            Text("关闭（原帧）").tag(0)
                            Text("双倍流畅").tag(1)
                            Text("跟随屏幕").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Toggle("播放时默认显示性能信息", isOn: Binding(
                        get: { settings.bool("hud") },
                        set: { on in
                            settings.set("hud", on)
                            QualityPlugin.live?.state.debugHud = on
                        }))
                        .tint(Theme.accent)
                        .font(.system(size: 12.5))
                    let remembered = QualityState.rememberedShowCount
                    if remembered > 0 {
                        ArohaHairline()
                        HStack {
                            Text("已为 \(remembered) 部番单独记住配方与补帧")
                                .font(.system(size: 12.5)).foregroundStyle(Theme.secondaryText)
                            Spacer()
                            Button("全部恢复默认") { QualityState.forgetAllShows() }.controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    /// Writes a global default; the live player follows when no show memory is bound.
    private func setGlobal(_ key: String, _ value: Any) {
        settings.set(key, value)
        guard let live = QualityPlugin.live, live.state.currentShowKey == nil else { return }
        live.state.reloadGlobals()
    }
}

/// Card used by the video plugins' config views.
struct VideoConfigCard<Extra: View>: View {
    let title: String
    let note: String
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.onBackground)
            Text(note).font(.system(size: 12)).lineSpacing(2.5).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            extra()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.outline, lineWidth: 1))
    }
}
