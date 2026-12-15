import Foundation
import Observation
import ArohaCore
import ArohaPluginSDK

/// Cache paths of 离线预补帧. Pure and cheap, so 画质增强 can ask "is this file a pre-interpolated copy?" without the
/// pre-interp plugin being on.
enum PreInterpPaths {
    static var cacheDir: URL { ArohaPaths.caches.appendingPathComponent("PreInterp", isDirectory: true) }
    static var tmpDir: URL { cacheDir.appendingPathComponent("tmp", isDirectory: true) }
    static var indexURL: URL { cacheDir.appendingPathComponent("index.json") }

    static var dirPrefix: String {
        let path = cacheDir.standardizedFileURL.resolvingSymlinksInPath().path
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// mpv `path` (plain path or file:// URL) points into the cache.
    static func isCacheFile(_ path: String) -> Bool {
        let raw: String
        if path.hasPrefix("file://"), let parsed = URL(string: path) { raw = parsed.path } else { raw = path }
        guard raw.hasPrefix("/") else { return false }
        let normalized = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path
        return normalized.hasPrefix(dirPrefix) && FileManager.default.fileExists(atPath: normalized)
    }

    static func sanitizedFileStem(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let res = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return res.isEmpty ? UUID().uuidString : String(res.prefix(80))
    }
}

/// Offline VideoToolbox frame-interpolation queue (48 / 60 fps) with a bounded LRU disk cache under
/// `~/Library/Caches/Aroha/PreInterp/`. Port of v1 `ArohaPreInterp`; keys are `MediaItem.id` ("server/item").
/// Created lazily (first use by the plugin or its config view), so nothing runs while the module is off.
@MainActor @Observable
final class PreInterpStore {
    static let shared = PreInterpStore()

    enum JobState: Equatable, Sendable {
        case idle
        case queued
        case working(progress: Double, stage: String)
        case ready(URL)
        case failed(String)
    }

    struct CachedEntry: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var title: String
        var episodeLabel: String
        var fileName: String
        var targetFps: Int
        var byteSize: Int64
        var createdAt: Date
    }

    private struct IndexFile: Codable {
        var entries: [CachedEntry]
        var lastUsedAt: [String: Date]?
    }

    private struct Job {
        let key: String
        let item: MediaItem
        let fps: Int
    }

    static var settings: PluginSettings { PluginSettings(pluginId: PreInterpPlugin.id) }

    private(set) var entries: [CachedEntry] = []
    private(set) var totalBytes: Int64 = 0
    private var states: [String: JobState] = [:]
    private var lastUsedAt: [String: Date] = [:]
    private var pending: [Job] = []
    private var activeKey: String?
    private var activeTask: Task<Void, Never>?

    var targetFps: Int {
        get { let v = Int(Self.settings.double("fps", default: 60)); return v == 48 ? 48 : 60 }
        set { Self.settings.set("fps", Double(newValue == 48 ? 48 : 60)) }
    }
    var maxCacheGB: Double {
        get { max(1, Self.settings.double("maxGB", default: 15)) }
        set { Self.settings.set("maxGB", max(1, newValue)); enforceLRUCap() }
    }

    private init() {
        let fm = FileManager.default
        try? fm.createDirectory(at: PreInterpPaths.cacheDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: PreInterpPaths.tmpDir)
        loadIndex()
    }

    // MARK: Queries

    func state(for key: String) -> JobState {
        if let s = states[key] { return s }
        if let url = fileURL(key) { return .ready(url) }
        return .idle
    }

    /// The cached copy of an item, if one is complete on disk. Marks it recently used.
    func cachedURL(for item: MediaItem) -> URL? {
        guard let url = fileURL(item.id) else { return nil }
        lastUsedAt[item.id] = Date()
        saveIndex()
        return url
    }

    func hasCache(_ item: MediaItem) -> Bool { fileURL(item.id) != nil }

    private func fileURL(_ key: String) -> URL? {
        guard let entry = entries.first(where: { $0.id == key }), !entry.fileName.isEmpty else { return nil }
        let url = PreInterpPaths.cacheDir.appendingPathComponent(entry.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Queue

    func enqueue(_ item: MediaItem) {
        let key = item.id
        switch state(for: key) {
        case .queued, .working: return
        case .ready(let url):
            if FileManager.default.fileExists(atPath: url.path), entries.first(where: { $0.id == key })?.targetFps == targetFps { return }
        default: break
        }
        let fps = targetFps
        states[key] = .queued
        if !entries.contains(where: { $0.id == key }) {
            entries.insert(CachedEntry(id: key, title: Self.showTitle(item), episodeLabel: Self.episodeLabel(item), fileName: "",
                                       targetFps: fps, byteSize: 0, createdAt: Date()), at: 0)
        }
        pending.removeAll { $0.key == key }
        pending.append(Job(key: key, item: item, fps: fps))
        pump()
    }

    func cancel(key: String) {
        pending.removeAll { $0.key == key }
        if activeKey == key {
            activeTask?.cancel()
            activeTask = nil
            activeKey = nil
        }
        if let url = fileURL(key) {
            states[key] = .ready(url)
        } else {
            entries.removeAll { $0.id == key }
            states.removeValue(forKey: key)
            saveIndex()
        }
        pump()
    }

    /// Stops everything queued or running (module switched off); finished files stay.
    func cancelAll() {
        let queued = pending.map(\.key)
        pending.removeAll()
        for key in queued { cancel(key: key) }
        if let key = activeKey { cancel(key: key) }
    }

    func remove(key: String) {
        cancel(key: key)
        if let idx = entries.firstIndex(where: { $0.id == key }) {
            let name = entries[idx].fileName
            if !name.isEmpty { try? FileManager.default.removeItem(at: PreInterpPaths.cacheDir.appendingPathComponent(name)) }
            entries.remove(at: idx)
        }
        lastUsedAt.removeValue(forKey: key)
        states.removeValue(forKey: key)
        saveIndex()
    }

    func clearAll() {
        pending.removeAll()
        activeTask?.cancel()
        activeTask = nil
        activeKey = nil
        for entry in entries where !entry.fileName.isEmpty {
            try? FileManager.default.removeItem(at: PreInterpPaths.cacheDir.appendingPathComponent(entry.fileName))
        }
        try? FileManager.default.removeItem(at: PreInterpPaths.tmpDir)
        entries = []
        lastUsedAt = [:]
        states = [:]
        saveIndex()
    }

    private func pump() {
        guard activeTask == nil, !pending.isEmpty else { return }
        let job = pending.removeFirst()
        activeKey = job.key
        states[job.key] = .working(progress: 0, stage: "准备下载")
        activeTask = Task { @MainActor [weak self] in await self?.run(job) }
    }

    private func run(_ job: Job) async {
        defer {
            if activeKey == job.key {
                activeKey = nil
                activeTask = nil
            }
            pump()
        }
        let workDir = PreInterpPaths.tmpDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            guard let client = ServerManager.shared.client(job.item.ref.serverId) else {
                throw PreInterpWorker.PipelineError.message("无法解析影片直链（服务器未登录）")
            }
            let source = try await client.playbackSource(for: job.item, startPosition: 0, audioStream: nil, subtitleStream: nil)
            guard source.isDirectPlay else {
                throw PreInterpWorker.PipelineError.message("服务器未提供原文件直链，无法离线预补帧")
            }
            try Task.checkCancellation()
            let stem = PreInterpPaths.sanitizedFileStem("\(job.key)_\(job.fps)fps")
            let key = job.key
            let finalURL = try await PreInterpWorker.process(
                sourceURL: source.url, headers: source.headers, targetFps: job.fps,
                workDir: workDir, outputDir: PreInterpPaths.cacheDir, fileStem: stem
            ) { [weak self] progress, stage in
                Task { @MainActor [weak self] in
                    guard let self, self.activeKey == key else { return }
                    self.states[key] = .working(progress: min(1, max(0, progress)), stage: stage)
                }
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: finalURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            if let old = entries.first(where: { $0.id == job.key }), !old.fileName.isEmpty, old.fileName != finalURL.lastPathComponent {
                try? FileManager.default.removeItem(at: PreInterpPaths.cacheDir.appendingPathComponent(old.fileName))
            }
            entries.removeAll { $0.id == job.key }
            entries.insert(CachedEntry(id: job.key, title: Self.showTitle(job.item), episodeLabel: Self.episodeLabel(job.item),
                                       fileName: finalURL.lastPathComponent, targetFps: job.fps, byteSize: size, createdAt: Date()), at: 0)
            lastUsedAt[job.key] = Date()
            states[job.key] = .ready(finalURL)
            enforceLRUCap(protect: job.key)
            saveIndex()
            Log.info("preinterp", "done \(job.key) \(job.fps)fps \(size) bytes")
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: workDir)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            if Task.isCancelled { return }
            if let existing = entries.first(where: { $0.id == job.key }), existing.fileName.isEmpty {
                entries.removeAll { $0.id == job.key }
            }
            states[job.key] = .failed(error.localizedDescription)
            saveIndex()
            Log.warn("preinterp", "failed \(job.key): \(error.localizedDescription)")
        }
    }

    // MARK: LRU + index

    private func enforceLRUCap(protect: String? = nil) {
        let cap = Int64(maxCacheGB * 1024 * 1024 * 1024)
        var total = entries.reduce(Int64(0)) { $0 + $1.byteSize }
        guard total > cap else { return }
        let victims = entries
            .filter { !$0.fileName.isEmpty && $0.id != protect && $0.id != activeKey }
            .sorted { (lastUsedAt[$0.id] ?? $0.createdAt) < (lastUsedAt[$1.id] ?? $1.createdAt) }
        for v in victims where total > cap {
            try? FileManager.default.removeItem(at: PreInterpPaths.cacheDir.appendingPathComponent(v.fileName))
            entries.removeAll { $0.id == v.id }
            lastUsedAt.removeValue(forKey: v.id)
            states.removeValue(forKey: v.id)
            total -= v.byteSize
        }
        saveIndex()
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: PreInterpPaths.indexURL),
              let idx = try? JSONDecoder().decode(IndexFile.self, from: data) else { return }
        var valid: [CachedEntry] = []
        var used = idx.lastUsedAt ?? [:]
        for var entry in idx.entries where !entry.fileName.isEmpty {
            let url = PreInterpPaths.cacheDir.appendingPathComponent(entry.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value {
                entry.byteSize = size
            }
            valid.append(entry)
            if used[entry.id] == nil { used[entry.id] = entry.createdAt }
        }
        entries = valid
        lastUsedAt = used
        enforceLRUCap()
        saveIndex()
    }

    private func saveIndex() {
        let ready = entries.filter { !$0.fileName.isEmpty }
        totalBytes = ready.reduce(Int64(0)) { $0 + $1.byteSize }
        try? FileManager.default.createDirectory(at: PreInterpPaths.cacheDir, withIntermediateDirectories: true)
        let payload = IndexFile(entries: ready, lastUsedAt: lastUsedAt.filter { k, _ in ready.contains { $0.id == k } })
        try? JSONEncoder().encode(payload).write(to: PreInterpPaths.indexURL, options: .atomic)
    }

    // MARK: Labels

    static func showTitle(_ item: MediaItem) -> String { item.seriesTitle ?? item.title }
    static func episodeLabel(_ item: MediaItem) -> String {
        if let label = item.episodeLabel { return item.seriesTitle != nil ? "\(label) \(item.title)" : label }
        return item.year.map { "\($0)" } ?? ""
    }
}
