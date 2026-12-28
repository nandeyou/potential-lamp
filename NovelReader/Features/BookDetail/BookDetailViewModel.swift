import Foundation
import NovelKit

/// 详情页视图模型（M2：详情字段 + 目录预览；加入书架与阅读在 M3 接入）。
///
/// - `load` 先加载详情，成功后自动加载目录；
/// - 目录加载失败时 `canAddToBookshelf == false`（M3 起加入按钮据此禁用并给出重试）；
/// - 每次 `load` 递增 `generation`，旧的迟到结果直接丢弃。
@MainActor
final class BookDetailViewModel: ObservableObject {

    enum LoadPhase {
        case idle
        case loading
        case loaded
        case failed
    }

    @Published private(set) var detailPhase: LoadPhase = .idle
    @Published private(set) var detail: BookDetailInfo?
    @Published private(set) var detailError: String?
    @Published private(set) var tocPhase: LoadPhase = .idle
    @Published private(set) var toc: [TOCEntry] = []
    @Published private(set) var tocError: String?

    private var generation = 0

    /// 目录加载成功且非空时才允许加入书架（M2 验收：目录加载失败时禁用加入）。
    var canAddToBookshelf: Bool {
        detailPhase == .loaded && tocPhase == .loaded && !toc.isEmpty
    }

    /// 加载详情并在成功后加载目录。
    func load(source: BookSource, bookURL: URL, engine: BookSourceEngine?) async {
        generation += 1
        let token = generation
        guard let engine else {
            detailPhase = .failed
            detailError = "书源引擎不可用（启动失败时无法联网解析）。"
            return
        }
        detailPhase = .loading
        detail = nil
        detailError = nil
        tocPhase = .idle
        toc = []
        tocError = nil
        do {
            let info = try await engine.detail(source: source, bookURL: bookURL)
            guard token == generation else { return }
            detail = info
            detailPhase = .loaded
        } catch {
            guard token == generation else { return }
            detailError = SourceDisplay.errorText(error)
            detailPhase = .failed
            return
        }
        await loadTOC(source: source, engine: engine, token: token)
    }

    /// 只重试目录（详情已加载成功时）。
    func retryTOC(source: BookSource, engine: BookSourceEngine?) async {
        guard let engine, detail != nil else { return }
        await loadTOC(source: source, engine: engine, token: generation)
    }

    private func loadTOC(source: BookSource, engine: BookSourceEngine, token: Int) async {
        guard let info = detail else { return }
        tocPhase = .loading
        toc = []
        tocError = nil
        do {
            let entries = try await engine.toc(source: source, detail: info)
            guard token == generation else { return }
            toc = entries
            tocPhase = .loaded
        } catch {
            guard token == generation else { return }
            tocError = SourceDisplay.errorText(error)
            tocPhase = .failed
        }
    }
}
