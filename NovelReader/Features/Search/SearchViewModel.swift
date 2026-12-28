import Foundation
import NovelKit

/// 单个书源在本次聚合搜索中的状态（M2 验收：每源状态正确流转）。
struct SearchSourceState: Identifiable {

    enum Phase {
        /// 已排队，等待调度器放行（单源限速 / 全局并发 ≤ 3）。
        case waiting
        /// 请求进行中（由 `waiting` 转入；结果返回后直接进入终态）。
        case running
        case succeeded(count: Int)
        case failed(String)
        case cancelled
    }

    let sourceID: String
    let sourceName: String
    var phase: Phase

    var id: String { sourceID }

    var isTerminal: Bool {
        switch phase {
        case .succeeded, .failed, .cancelled:
            return true
        case .waiting, .running:
            return false
        }
    }
}

/// 聚合搜索结果行：携带来源书源记录，点进详情时直接复用。
struct SearchResultRow: Identifiable {
    let item: SearchResultItem
    let source: BookSource
    let sourceName: String

    var id: String { "\(item.sourceID)|\(item.detailURL.absoluteString)|\(item.name)" }
}

/// 跨任务传递的单个书源搜索产出。
private struct SearchOutcome: Sendable {
    let generation: Int
    let sourceID: String
    let sourceName: String
    let items: [SearchResultItem]
    let errorText: String?
    let durationMs: Int
}

/// 聚合搜索视图模型（设计方案 SE-02 / 5.4）：
/// - 对所有已启用书源同时发起搜索；并发上限（3）与单源限速由共享的 `RequestScheduler` 在引擎内部保证；
/// - 每个书源完成即更新该源状态并追加其结果，单个源失败不影响其它源；
/// - 可取消：取消会取消在途 `Task`，迟到的结果因 `generation` 不匹配被丢弃，不会崩溃。
@MainActor
final class SearchViewModel: ObservableObject {

    @Published var keyword = ""
    @Published private(set) var states: [SearchSourceState] = []
    @Published private(set) var results: [SearchResultRow] = []
    @Published private(set) var isSearching = false
    @Published private(set) var hasSearched = false
    @Published var notice: String?
    @Published private(set) var fatalError: String?

    private var generation = 0
    private var runningTask: Task<Void, Never>?
    private var sourcesByID: [String: BookSource] = [:]

    var completedCount: Int {
        states.filter { $0.isTerminal }.count
    }

    /// 开始搜索（`engine` / `repository` 由视图从 `AppEnvironment` 传入，便于测试与解耦）。
    func startSearch(engine: BookSourceEngine?, repository: BookSourceRepository?) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notice = "请输入关键词（书名或作者）。"
            return
        }
        guard let engine else {
            fatalError = "书源引擎不可用（启动失败时无法联网搜索）。"
            return
        }
        guard let repository else {
            fatalError = "本地数据不可用，无法读取书源。"
            return
        }
        let sources: [BookSource]
        do {
            sources = try repository.fetchEnabled()
        } catch {
            fatalError = SourceDisplay.errorText(error)
            return
        }
        guard !sources.isEmpty else {
            fatalError = "没有启用的书源。请先到“书源”页导入并启用至少一个书源。"
            return
        }

        // 取消上一次搜索并开启新一代（旧任务的迟到结果会被丢弃）
        runningTask?.cancel()
        generation += 1
        let currentGeneration = generation
        keyword = trimmed
        fatalError = nil
        notice = nil
        hasSearched = true
        sourcesByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        states = sources.map { SearchSourceState(sourceID: $0.id, sourceName: $0.name, phase: .waiting) }
        results = []
        isSearching = true

        runningTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: SearchOutcome.self) { group in
                for source in sources {
                    group.addTask {
                        let started = ProcessInfo.processInfo.systemUptime
                        do {
                            let items = try await engine.search(source: source, keyword: trimmed)
                            let ms = Int(((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded())
                            return SearchOutcome(
                                generation: currentGeneration,
                                sourceID: source.id,
                                sourceName: source.name,
                                items: items,
                                errorText: nil,
                                durationMs: ms
                            )
                        } catch {
                            let ms = Int(((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded())
                            return SearchOutcome(
                                generation: currentGeneration,
                                sourceID: source.id,
                                sourceName: source.name,
                                items: [],
                                errorText: SearchErrorText.text(for: error),
                                durationMs: ms
                            )
                        }
                    }
                }
                for await outcome in group {
                    self.apply(outcome)
                    if outcome.generation != self.generation {
                        group.cancelAll()
                    }
                }
            }
            if self.generation == currentGeneration {
                self.isSearching = false
                self.runningTask = nil
                self.markUnfinishedAsCancelled()
            }
        }
    }

    /// 取消正在进行的聚合搜索：取消在途 `Task`，未完成的书源状态标记为“已取消”，已拿到的结果保留。
    func cancelSearch() {
        guard isSearching || runningTask != nil else { return }
        runningTask?.cancel()
        runningTask = nil
        generation += 1
        isSearching = false
        markUnfinishedAsCancelled()
    }

    private func markUnfinishedAsCancelled() {
        states = states.map { state in
            var copy = state
            switch copy.phase {
            case .waiting, .running:
                copy.phase = .cancelled
            case .succeeded, .failed, .cancelled:
                break
            }
            return copy
        }
    }

    private func apply(_ outcome: SearchOutcome) {
        guard outcome.generation == generation else { return }
        if let index = states.firstIndex(where: { $0.sourceID == outcome.sourceID }) {
            if let errorText = outcome.errorText {
                states[index].phase = .failed(errorText)
            } else {
                states[index].phase = .succeeded(count: outcome.items.count)
            }
        }
        guard outcome.errorText == nil, let source = sourcesByID[outcome.sourceID] else { return }
        for item in outcome.items {
            results.append(SearchResultRow(item: item, source: source, sourceName: outcome.sourceName))
        }
    }
}

/// 聚合搜索里单个书源失败的展示文案（保留 `AppError` 的分类文案与“不绕过”提示）。
enum SearchErrorText {

    static func text(for error: Error) -> String {
        if let appError = error as? AppError {
            if case let .network(failure) = appError, failure.kind == .cancelled {
                return "已取消"
            }
            return appError.errorDescription ?? "请求失败"
        }
        return SourceDisplay.errorText(error)
    }
}
