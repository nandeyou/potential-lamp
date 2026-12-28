import SwiftUI
import NovelKit

/// 搜索页（M2）：跨已启用书源的聚合搜索。
///
/// - 每个书源一行状态（等待 / 请求中 / N 条 / 失败原因 / 已取消），每完成一个源即时更新；
/// - 结果行展示书名、作者、来源、最新章节，点进详情页；
/// - 单个源失败不影响其它源；搜索中可取消；全部在途请求经共享调度器（单源限速、全局并发 ≤ 3）。
struct SearchView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var model = SearchViewModel()

    var body: some View {
        NavigationStack {
            Group {
                if let fatalError = model.fatalError {
                    ScrollView {
                        VStack(spacing: 12) {
                            ErrorStateView(
                                title: "无法搜索",
                                message: fatalError,
                                systemImage: "exclamationmark.triangle",
                                retryTitle: "重试",
                                onRetry: runSearch
                            )
                            .frame(minHeight: 260)
                        }
                        .padding(.horizontal, AppTheme.pagePadding)
                        .padding(.top, 24)
                    }
                } else if !model.hasSearched {
                    ScrollView {
                        VStack(spacing: 16) {
                            ErrorStateView(
                                title: "跨书源搜索",
                                message: "在上方输入书名或作者后回车。搜索会同时请求所有已启用的书源：同一书源遵守最小请求间隔，全局最多 3 个请求在途；单个书源失败不影响其它书源；随时可以取消。",
                                systemImage: "magnifyingglass"
                            )
                            VStack(alignment: .leading, spacing: 6) {
                                Text("合规说明")
                                    .font(.footnote.weight(.semibold))
                                ComplianceNoticeView()
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, AppTheme.pagePadding)
                        .padding(.top, 24)
                        .padding(.bottom, 24)
                    }
                } else {
                    resultList
                }
            }
            .navigationTitle("搜索")
            .searchable(text: $model.keyword, placement: .navigationBarDrawer(displayMode: .always), prompt: "书名或作者")
            .onSubmit(of: .search) { runSearch() }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if model.isSearching {
                        Button("取消") { model.cancelSearch() }
                    }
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
    }

    private func runSearch() {
        model.startSearch(engine: environment.engine, repository: environment.bookSources)
    }

    // MARK: - 结果列表

    private var resultList: some View {
        List {
            Section {
                ForEach(model.states) { state in
                    SourceStatusRow(state: state)
                }
            } header: {
                Text(model.isSearching
                     ? "书源状态（已完成 \(model.completedCount)/\(model.states.count)）"
                     : "书源状态（\(model.completedCount)/\(model.states.count)）")
            }

            if model.isSearching {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在搜索“\(model.keyword)”…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("取消") { model.cancelSearch() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }

            Section {
                if model.results.isEmpty {
                    Text(model.isSearching
                         ? "等待各书源返回结果…"
                         : "没有找到结果。可以换一个关键词，或查看上方书源状态里的失败原因。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.results) { row in
                        NavigationLink {
                            BookDetailView(
                                source: row.source,
                                bookURL: row.item.detailURL,
                                initialName: row.item.name,
                                initialAuthor: row.item.author,
                                sourceName: row.sourceName
                            )
                        } label: {
                            SearchResultRowView(row: row)
                        }
                    }
                }
            } header: {
                Text("搜索结果（\(model.results.count)）")
            } footer: {
                Text("结果包含书名、作者、来源与最新章节；点一条进入详情页查看简介与目录预览。单个书源失败只影响该源，其余结果照常展示。")
            }
        }
        .listStyle(.insetGrouped)
    }
}

// MARK: - 书源状态行

private struct SourceStatusRow: View {

    let state: SearchSourceState

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            icon
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.sourceName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var icon: some View {
        switch state.phase {
        case .waiting:
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "minus.circle")
                .foregroundStyle(.secondary)
        }
    }

    private var detailText: String {
        switch state.phase {
        case .waiting:
            return "等待中（受单源限速或全局并发 ≤ 3 约束）"
        case .running:
            return "请求中…"
        case let .succeeded(count):
            return count == 0 ? "无结果" : "\(count) 条结果"
        case let .failed(message):
            return "失败：\(message)"
        case .cancelled:
            return "已取消"
        }
    }

    private var detailColor: Color {
        switch state.phase {
        case .succeeded:
            return .green
        case .failed:
            return .red
        case .waiting, .running, .cancelled:
            return .secondary
        }
    }
}

// MARK: - 结果行

private struct SearchResultRowView: View {

    let row: SearchResultRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(row.item.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(row.sourceName)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(AppTheme.accent.opacity(0.12), in: Capsule())
                    .lineLimit(1)
            }
            Text(row.item.author.isEmpty ? "作者未知" : row.item.author)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let latest = row.item.latestChapter {
                Text("最新：\(latest)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}
