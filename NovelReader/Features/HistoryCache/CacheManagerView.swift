import SwiftUI
import NovelKit

/// 缓存管理动作（确认弹窗的载荷）。
enum CacheClearAction: Identifiable {
    case book(BookCacheUsage)
    case all

    var id: String {
        switch self {
        case let .book(usage):
            return "book-\(usage.bookID)"
        case .all:
            return "all"
        }
    }
}

/// 缓存管理视图模型（HC-02 / HC-03）：总览统计、按书清理、清除全部、上限调整与 LRU 淘汰。
@MainActor
final class CacheManagerViewModel: ObservableObject {

    @Published private(set) var statistics = CacheStatistics(cachedChapterCount: 0, totalBytes: 0, bookCount: 0)
    @Published private(set) var usage: [BookCacheUsage] = []
    @Published var pendingAction: CacheClearAction?
    @Published var notice: String?

    func reload(environment: AppEnvironment) {
        guard let cacheService = environment.cacheService else { return }
        statistics = (try? cacheService.statistics()) ?? CacheStatistics(cachedChapterCount: 0, totalBytes: 0, bookCount: 0)
        usage = (try? cacheService.usageByBook()) ?? []
    }

    func requestClear(_ usage: BookCacheUsage) {
        pendingAction = .book(usage)
    }

    func requestClearAll() {
        pendingAction = .all
    }

    func cancel() {
        pendingAction = nil
    }

    func confirm(environment: AppEnvironment) {
        guard let action = pendingAction else { return }
        pendingAction = nil
        guard let cacheService = environment.cacheService else { return }
        do {
            switch action {
            case let .book(usage):
                let removed = try cacheService.clear(bookID: usage.bookID)
                notice = "已清除《\(usage.title)》的 \(removed) 章缓存；阅读 / 听书进度与历史不受影响。"
            case .all:
                let removed = try cacheService.clearAll()
                notice = "已清除全部缓存（\(removed) 章）；书架、目录、阅读 / 听书进度与历史不受影响。"
            }
        } catch {
            notice = "清除缓存失败：\(SourceDisplay.errorText(error))"
        }
        reload(environment: environment)
        NotificationCenter.default.post(name: .novelReaderLibraryChanged, object: nil)
    }

    /// 调整缓存上限并立即按 LRU 淘汰超出部分。
    func applyLimit(_ limitBytes: Int, environment: AppEnvironment, settings: ReaderSettingsStore) {
        settings.cacheLimitBytes = limitBytes
        guard let cacheService = environment.cacheService else { return }
        do {
            let result = try cacheService.enforceLimit(maxBytes: limitBytes, protectedBookID: nil)
            if result.evictedChapterIDs.isEmpty {
                notice = "缓存上限已设为 \(settings.cacheLimitText)；当前占用未超限，无需淘汰。"
            } else {
                notice = "缓存上限已设为 \(settings.cacheLimitText)；按最近访问时间从早到晚淘汰了 \(result.evictedChapterIDs.count) 章缓存。"
            }
        } catch {
            notice = "调整缓存上限失败：\(SourceDisplay.errorText(error))"
        }
        reload(environment: environment)
        NotificationCenter.default.post(name: .novelReaderLibraryChanged, object: nil)
    }
}

/// 历史与缓存 → 缓存管理页（HC-02 / HC-03）：总章节数与占用、按书占用与清理、清除全部、上限 50 / 100 / 300 MB。
struct CacheManagerView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settings: ReaderSettingsStore
    @StateObject private var model = CacheManagerViewModel()

    var body: some View {
        List {
            Section {
                LabeledContent("缓存占用", value: Self.byteText(model.statistics.totalBytes))
                LabeledContent("缓存章节", value: "\(model.statistics.cachedChapterCount) 章")
                LabeledContent("涉及书籍", value: "\(model.statistics.bookCount) 本")
            } header: {
                Text("总览")
            } footer: {
                Text("缓存只保存清洗后的章节正文（纯文本），不保存原始 HTML；数据库与封面不进入 iCloud 备份。")
            }

            Section {
                Picker("上限", selection: Binding(
                    get: { settings.cacheLimitBytes },
                    set: { newValue in
                        model.applyLimit(newValue, environment: environment, settings: settings)
                    }
                )) {
                    ForEach(CacheService.limitOptionsBytes, id: \.self) { bytes in
                        Text(Self.optionTitle(bytes, current: settings.cacheLimitBytes)).tag(bytes)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("缓存上限")
            } footer: {
                Text("超过上限时按最近访问时间从早到晚淘汰（LRU），当前打开的书最后淘汰；单章正文超过 2 MB 不缓存。调低上限会立即按 LRU 淘汰。")
            }

            Section {
                if model.usage.isEmpty {
                    Text("书架上还没有书。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.usage) { usage in
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(usage.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text("已缓存 \(usage.cachedChapterCount)/\(usage.totalChapters) 章 · \(Self.byteText(usage.bytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button("清除") {
                                model.requestClear(usage)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(usage.cachedChapterCount == 0)
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("按书清理")
            } footer: {
                Text("清除缓存只删除章节正文缓存并把章节状态复位为“未缓存”，不影响书架、目录、阅读 / 听书进度与历史。若正在阅读或听这本书，清除后未再次缓存前将无法离线阅读。")
            }

            Section {
                Button(role: .destructive) {
                    model.requestClearAll()
                } label: {
                    Label("清除全部缓存", systemImage: "trash")
                }
                .disabled(model.statistics.cachedChapterCount == 0)
            } footer: {
                Text("清除全部缓存同样只动缓存与章节状态；阅读 / 听书进度与历史保持不变。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("缓存管理")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.reload(environment: environment)
        }
        .confirmationDialog(
            "确认清除缓存？",
            isPresented: Binding(
                get: { model.pendingAction != nil },
                set: { presented in
                    if !presented {
                        model.cancel()
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: model.pendingAction
        ) { action in
            switch action {
            case let .book(usage):
                Button("清除《\(usage.title)》的缓存", role: .destructive) {
                    model.confirm(environment: environment)
                }
            case .all:
                Button("清除全部缓存", role: .destructive) {
                    model.confirm(environment: environment)
                }
            }
            Button("取消", role: .cancel) {
                model.cancel()
            }
        } message: { action in
            switch action {
            case let .book(usage):
                Text("将删除《\(usage.title)》已缓存的 \(usage.cachedChapterCount) 章正文（约 \(Self.byteText(usage.bytes))）。若正在阅读或听这本书，清除后需重新联网获取。进度与历史保留。")
            case .all:
                Text("将删除全部 \(model.statistics.cachedChapterCount) 章缓存（约 \(Self.byteText(model.statistics.totalBytes))）。若当前正在阅读或听书，清除后需重新联网获取。进度与历史保留。")
            }
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { model.notice != nil },
                set: { presented in
                    if !presented {
                        model.notice = nil
                    }
                }
            ),
            presenting: model.notice
        ) { _ in
            Button("知道了", role: .cancel) {}
        } message: { text in
            Text(text)
        }
    }

    private static func optionTitle(_ bytes: Int, current: Int) -> String {
        "\(bytes / (1024 * 1024)) MB"
    }

    private static func byteText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
