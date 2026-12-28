import SwiftUI

/// NovelReader 入口：注入全局依赖（`AppEnvironment`）、听书控制器（`AppEnvironment.tts`）
/// 与本地阅读设置（`ReaderSettingsStore`）。
@main
struct NovelReaderApp: App {

    @StateObject private var environment = AppEnvironment()
    @StateObject private var readerSettings = ReaderSettingsStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(environment)
                .environmentObject(environment.tts)
                .environmentObject(readerSettings)
                .tint(AppTheme.accent)
        }
    }
}
