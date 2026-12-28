import SwiftUI
import Foundation

/// 设置页（M3：阅读设置、最近阅读、缓存管理与服务状态；M4 起增加听书设置）。
struct SettingsView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var readerSettings: ReaderSettingsStore
    @State private var showReaderSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section("关于") {
                    LabeledContent("版本", value: Self.versionText)
                    LabeledContent("当前阶段", value: "M3 · 书架、阅读器、缓存与历史")
                }

                Section("阅读与缓存") {
                    LabeledContent("阅读服务", value: environment.readerStatusText)
                    LabeledContent("当前字号 / 行距", value: "\(Int(readerSettings.fontSize)) / \(String(format: "%.1f", readerSettings.lineSpacing))")
                    LabeledContent("缓存上限", value: readerSettings.cacheLimitText)
                    Button {
                        showReaderSettings = true
                    } label: {
                        Label("打开阅读设置（字号 / 行距 / 主题）", systemImage: "textformat.size")
                    }
                    NavigationLink {
                        HistoryView()
                    } label: {
                        Label("最近阅读", systemImage: "clock.arrow.circlepath")
                    }
                    NavigationLink {
                        CacheManagerView()
                    } label: {
                        Label("缓存管理", systemImage: "externaldrive")
                    }
                }

                Section("书源引擎") {
                    LabeledContent("联网状态", value: environment.engineStatusText)
                    Text("联网只用于按你导入的书源规则请求公开页面；请求使用不保存 Cookie 与缓存的临时会话，不维护登录态；响应体上限 5 MB，超时与重试有上限，遇到登录 / 验证码 / 付费提示只提示原因、不做任何绕过。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("本地数据") {
                    LabeledContent("数据库", value: environment.storeStatusText)
                    if let path = environment.databasePath {
                        Text(path)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text("书架、进度、缓存与书源只保存在本机 Application Support/NovelReader/，不进 iCloud 备份，不上传任何服务器。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("合规说明") {
                    ComplianceNoticeView()
                }
            }
            .navigationTitle("设置")
            .sheet(isPresented: $showReaderSettings) {
                ReaderSettingsSheet()
                    .environmentObject(readerSettings)
            }
        }
    }

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}

/// 合规声明正文（设置页与书源页共用同一份文案）。
struct ComplianceNoticeView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("· 本应用不内置任何书源，也不提供书源下载；书源由你自行导入，仅用于解析你有权访问的公开内容。")
            Text("· 不绕过付费墙、DRM、登录、验证码或任何反爬机制；遇到访问受限时只提示原因，不做任何绕过尝试。")
            Text("· 听书只使用系统语音（不联网 TTS）；联网仅用于按你导入的书源规则请求公开页面（默认仅 HTTPS，不保存 Cookie / 登录态）。")
            Text("· 日志与错误摘要不记录正文、Cookie 或 Token；数据库与封面目录不进入 iCloud 备份。")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}
