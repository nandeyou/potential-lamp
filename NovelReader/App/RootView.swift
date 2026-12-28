import SwiftUI

/// 四 Tab 壳：书架 / 搜索 / 书源 / 设置。
/// M3 起书架、阅读器、目录、历史与缓存管理已接入；M4 接入听书后，会在这里通过 `.safeAreaInset(edge: .bottom)` 叠加迷你播放器。
struct RootView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @State private var selectedTab: AppTab = .bookshelf

    var body: some View {
        if let failure = environment.startupFailure {
            ErrorStateView(
                title: "本地数据无法打开",
                message: failure,
                systemImage: "externaldrive.badge.xmark"
            )
            .background(Color(uiColor: .systemGroupedBackground))
        } else {
            TabView(selection: $selectedTab) {
                BookshelfView()
                    .tabItem { Label("书架", systemImage: "books.vertical") }
                    .tag(AppTab.bookshelf)
                SearchView()
                    .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                    .tag(AppTab.search)
                SourceListView()
                    .tabItem { Label("书源", systemImage: "square.stack.3d.up") }
                    .tag(AppTab.sources)
                SettingsView()
                    .tabItem { Label("设置", systemImage: "gearshape") }
                    .tag(AppTab.settings)
            }
        }
    }
}

/// 底部四个 Tab 的标识。
enum AppTab: Hashable {
    case bookshelf
    case search
    case sources
    case settings
}
