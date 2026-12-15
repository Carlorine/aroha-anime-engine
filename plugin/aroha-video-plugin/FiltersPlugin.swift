import SwiftUI
import ArohaCore
import ArohaDesign
import ArohaPlayer
import ArohaPluginSDK

/// 更多滤镜 (`aroha.filters`): adds the stylised looks (油画, 赛璐璐) to 画质增强's filter list. The quality plugin reads
/// `PluginHost.shared.isActive(FiltersPlugin.id)`; this plugin only exists as an on/off switch plus a menu shortcut.
@MainActor
final class FiltersPlugin: BuiltinPlugin {
    static let id = "aroha.filters"
    static let manifest = PluginManifest(
        id: id, name: "更多滤镜",
        summary: "在画质面板的滤镜里加入油画、赛璐璐等风格化滤镜；更多风格还在研究中",
        symbol: "camera.filters", tint: "#F29E4D", enabledByDefault: false, category: "画质")

    init() {}

    func activate(_ context: PluginContext) async {
        context.add(PlayerMenuEntry(id: "aroha.filters.menu", order: 11) { _ in
            guard let quality = QualityPlugin.live else { return nil }
            let s = quality.state
            let styles = QualityFilters.all.filter(\.style)
            return PluginMenuItem(id: "aroha.filters.style", title: "风格化滤镜", symbol: "camera.filters", kind: .picker(
                options: [("none", "不使用")] + styles.map { ($0.id, $0.label) },
                selected: { s.activeFilter.flatMap { $0.style ? $0.id : nil } ?? "none" },
                select: { s.compare = false; s.filter = $0 }))
        })
        // A style filter chosen earlier comes back now.
        QualityPlugin.live?.apply(force: true)
    }

    func deactivate() {
        // The host marks us inactive right after this returns; re-apply then so a style filter drops off.
        Task { @MainActor in QualityPlugin.live?.apply(force: true) }
    }
}

struct FiltersConfigView: View {
    var body: some View {
        VideoConfigCard(title: "风格化滤镜", note: "开启后，播放时画质面板的「滤镜」里会多出风格化选项：油画（笔触化，较吃 GPU）、赛璐璐（色阶分层加描边）。更多风格（素描、水彩、像素、CRT 等）还在检索评估，之后会陆续加入。") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(QualityFilters.all.filter(\.style), id: \.id) { f in
                    HStack(spacing: 8) {
                        Text(f.label).font(.system(size: 12, weight: .medium))
                        Text(f.note).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryText)
                    }
                }
                if !PluginHost.shared.isActive(QualityPlugin.id) {
                    Text("需要同时开启「画质增强」才会生效。")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryText)
                }
            }
        }
    }
}
