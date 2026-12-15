import ArohaPluginSDK

extension BuiltinPlugins {
    /// 画质增强 (on by default), 更多滤镜, 离线预补帧. Config views are static so they open without activating the plugin.
    @MainActor static func registerVideoPlugins(_ host: PluginHost) {
        host.register(QualityPlugin.self, config: { PluginConfigView { QualityConfigView() } })
        host.register(FiltersPlugin.self, config: { PluginConfigView { FiltersConfigView() } })
        host.register(PreInterpPlugin.self, config: { PluginConfigView { PreInterpConfigView() } })
    }
}
