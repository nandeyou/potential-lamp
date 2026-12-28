import SwiftUI

/// NovelReader 入口。M1 阶段只装配本地数据层（不创建任何网络组件）。
@main
struct NovelReaderApp: App {

    @StateObject private var environment = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(environment)
                .tint(AppTheme.accent)
        }
    }
}
