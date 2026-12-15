import SwiftUI
import AppKit
import ArohaCore
import ArohaDesign
import ArohaPlayer
import ArohaPluginSDK

/// 离线预补帧 (`aroha.preinterp`): re-encode an episode at 48/60 fps with VideoToolbox's frame interpolation ahead of
/// time, then play the cached copy instead of interpolating live (no realtime GPU, less heat).
///
/// The cached copy replaces the request's URL through a `PlayerModel` request rewriter, before track providers and
/// `loadfile`, so external subtitles and plugin tracks apply to it as usual.
@MainActor
final class PreInterpPlugin: BuiltinPlugin {
    static let id = "aroha.preinterp"
    static let manifest = PluginManifest(
        id: id, name: "离线预补帧",
        summary: "提前对选定动画单集用苹果系统补帧离线处理并缓存，播放时零卡顿低发热",
        symbol: "film.stack", tint: "#59B8F5", enabledByDefault: false, category: "画质")

    static var autoUse: Bool { PreInterpStore.settings.bool("autoUse", default: true) }

    private var context: PluginContext?
    private var rewriterId: UUID?
    /// Items the user switched back to the original for (this session).
    private var optedOut: Set<String> = []
    /// Items the user explicitly switched to the cached copy (even with auto use off).
    private var forced: Set<String> = []
    /// The server URL + headers a rewritten request had, to switch back.
    private var originals: [String: (url: URL, headers: [String: String])] = [:]

    init() {}

    func activate(_ context: PluginContext) async {
        self.context = context
        let store = PreInterpStore.shared

        context.add(ItemAction(id: "aroha.preinterp.action") { item in
            guard Self.supports(item) else { return nil }
            let key = item.id
            switch store.state(for: key) {
            case .queued, .working:
                return PluginMenuItem(id: "aroha.preinterp.cancel", title: "取消预补帧", symbol: "xmark.circle",
                                      kind: .action { store.cancel(key: key) })
            case .ready:
                return PluginMenuItem(id: "aroha.preinterp.remove", title: "删除预补帧缓存", symbol: "trash",
                                      kind: .action { store.remove(key: key) })
            case .idle, .failed:
                return PluginMenuItem(id: "aroha.preinterp.enqueue", title: "预补帧此集", symbol: "film.stack",
                                      kind: .action { store.enqueue(item) })
            }
        })

        context.add(DetailBadge(id: "aroha.preinterp.badge", order: 50) { item in
            guard Self.supports(item) else { return nil }
            if case .idle = store.state(for: item.id) { return nil }
            return AnyView(PreInterpBadge(store: store, key: item.id))
        })

        context.add(PlayerMenuEntry(id: "aroha.preinterp.menu", order: 20) { [weak self] player in
            guard let self, let request = player.request, let item = request.item,
                  store.hasCache(item) || Self.isCached(request) else { return nil }
            return PluginMenuItem(id: "aroha.preinterp.use", title: "使用离线预补帧版本", symbol: "film.stack", kind: .toggle(
                isOn: { Self.isCached(player.request) },
                set: { [weak self] on in self?.setUseCache(on, player: player) }))
        })

        rewriterId = context.player.addRequestRewriter { [weak self] request in self?.rewrite(request) }
    }

    func deactivate() {
        if let rewriterId { context?.player.removeRequestRewriter(rewriterId) }
        rewriterId = nil
        PreInterpStore.shared.cancelAll()
        context = nil
    }

    static func supports(_ item: MediaItem) -> Bool {
        switch item.kind {
        case .episode, .movie, .video: true
        default: false
        }
    }

    static func isCached(_ request: PlaybackRequest?) -> Bool {
        guard let url = request?.url, url.isFileURL else { return false }
        return PreInterpPaths.isCacheFile(url.path)
    }

    // MARK: Swap

    /// Points a server request at the cached copy when there is one (and the user hasn't opted out).
    private func rewrite(_ request: PlaybackRequest) -> PlaybackRequest? {
        guard let item = request.item, Self.supports(item), !Self.isCached(request),
              !optedOut.contains(item.id), Self.autoUse || forced.contains(item.id),
              let url = PreInterpStore.shared.cachedURL(for: item) else { return nil }
        originals[item.id] = (request.url, request.headers)
        var r = request
        r.url = url
        r.headers = [:]
        Log.info("preinterp", "playing cached copy of \(item.id)")
        return r
    }

    /// Reloads the current item at the current position, from the cache or the original.
    private func setUseCache(_ on: Bool, player: PlayerModel) {
        guard var request = player.request, let item = request.item else { return }
        if on {
            optedOut.remove(item.id)
            forced.insert(item.id)
        } else {
            optedOut.insert(item.id)
            forced.remove(item.id)
            guard let original = originals[item.id] else { return }
            request.url = original.url
            request.headers = original.headers
        }
        if player.position > 1 { request.startPosition = player.position }
        player.load(request)
        context?.toast(on ? "已切换到离线预补帧版本" : "已切回原片")
    }
}

// MARK: - Views

/// Detail-page chip: 已缓存 / 处理中 x% / 排队中 / 预补帧失败.
struct PreInterpBadge: View {
    let store: PreInterpStore
    let key: String

    var body: some View {
        switch store.state(for: key) {
        case .idle:
            EmptyView()
        case .queued:
            chip("排队预补帧", symbol: "clock")
        case .working(let progress, _):
            chip("预补帧处理中 \(Int((progress * 100).rounded()))%", symbol: "film.stack")
        case .ready:
            let fps = store.entries.first { $0.id == key }?.targetFps
            chip("预补帧已缓存" + (fps.map { " · \($0)fps" } ?? ""), symbol: "checkmark.circle")
        case .failed(let message):
            chip("预补帧失败", symbol: "exclamationmark.triangle").help(message)
        }
    }

    private func chip(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.surfaceHigh, in: Capsule())
    }
}

/// Modules centre: target fps, cache cap, auto use, cache list with cancel / delete, clear.
struct PreInterpConfigView: View {
    @State private var store = PreInterpStore.shared

    var body: some View {
        let _ = PluginHost.shared.settingsVersion
        VideoConfigCard(title: "离线预补帧缓存", note: "开启后在剧集右键菜单里可一键离线生成 VideoToolbox 补帧副本；播放时直接读取本地成品，不占用实时 GPU。需要 macOS 26 或更新系统；非 MP4 片源需要 Homebrew 的 ffmpeg 转封装。") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("目标帧率").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondaryText)
                    Picker("", selection: Binding(get: { store.targetFps }, set: { store.targetFps = $0 })) {
                        Text("48 fps").tag(48)
                        Text("60 fps").tag(60)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("最大缓存上限").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.secondaryText)
                    Picker("", selection: Binding(get: { store.maxCacheGB }, set: { store.maxCacheGB = $0 })) {
                        Text("10 GB").tag(10.0)
                        Text("15 GB").tag(15.0)
                        Text("30 GB").tag(30.0)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Toggle("有缓存时自动播放预补帧版本", isOn: Binding(
                    get: { PreInterpPlugin.autoUse },
                    set: { PreInterpStore.settings.set("autoUse", $0) }))
                    .font(.system(size: 12.5))
                Divider()
                HStack {
                    let used = ByteCountFormatter.string(fromByteCount: store.totalBytes, countStyle: .file)
                    Text("已缓存：\(used) · \(store.entries.filter { !$0.fileName.isEmpty }.count) 集")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.secondaryText)
                    Spacer()
                    Button("在访达中显示") { NSWorkspace.shared.open(PreInterpPaths.cacheDir) }
                        .controlSize(.small)
                    Button("清空缓存", role: .destructive) { store.clearAll() }
                        .controlSize(.small)
                        .disabled(store.entries.isEmpty && store.totalBytes == 0)
                }
                if !store.entries.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(store.entries.enumerated()), id: \.element.id) { idx, entry in
                            if idx > 0 { Divider() }
                            row(entry)
                        }
                    }
                    .background(Theme.surfaceLow, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.outline, lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ entry: PreInterpStore.CachedEntry) -> some View {
        let job = store.state(for: entry.id)
        let size = ByteCountFormatter.string(fromByteCount: entry.byteSize, countStyle: .file)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text([entry.episodeLabel, "\(entry.targetFps) fps", entry.byteSize > 0 ? size : nil]
                        .compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                switch job {
                case .queued, .working:
                    Button("取消") { store.cancel(key: entry.id) }.controlSize(.mini)
                case .ready, .idle, .failed:
                    Button("删除", role: .destructive) { store.remove(key: entry.id) }.controlSize(.mini)
                }
            }
            switch job {
            case .working(let progress, let stage):
                HStack(spacing: 8) {
                    ProgressView(value: progress).controlSize(.small)
                    Text("\(stage) \(Int((progress * 100).rounded()))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                }
            case .queued:
                Text("排队等待处理…").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
            case .failed(let message):
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.error).lineLimit(2)
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
