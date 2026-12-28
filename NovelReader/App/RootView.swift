import SwiftUI

/// 四 Tab 壳：书架 / 搜索 / 书源 / 设置。
/// M4 起通过 `.safeAreaInset(edge: .bottom)` 在 Tab 栏上方叠加迷你播放器（有听书会话时显示），
/// 点迷你播放器或从书架的续听入口打开全屏播放器。
struct RootView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var tts: TTSController
    @State private var selectedTab: AppTab = .bookshelf
    @State private var showPlayer = false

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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if tts.hasActiveSession {
                    MiniPlayerView(onTap: { showPlayer = true })
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: tts.hasActiveSession)
            .fullScreenCover(isPresented: $showPlayer) {
                NowPlayingView()
                    .environmentObject(tts)
                    .environmentObject(environment)
            }
            .task {
                // 启动后不自动播放：有听书记录时只恢复暂停态迷你播放器
                tts.refreshVoiceOptions()
                tts.restoreDormantSession()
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
