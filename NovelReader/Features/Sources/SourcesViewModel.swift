import Foundation
import NovelKit

/// 书源列表行的展示模型（由 `BookSource` 列 + `raw_json` 派生的展示信息组成）。
struct SourceRowModel: Identifiable {
    let source: BookSource
    let host: String
    let enginesText: String
    let usesXPath: Bool
    let charsetText: String
    let queryCharsetText: String?

    var id: String { source.id }
    var name: String { source.name }
    var enabled: Bool { source.enabled }

    /// 上次测试结果（M2 接入测试按钮后才会有值；M1 恒为 nil）。
    var lastTestText: String? {
        guard let ok = source.lastTestOK else { return nil }
        return ok ? "上次测试通过" : "上次测试失败"
    }
}

/// 导入流程的两步（同一个 sheet 内切换，避免连续弹两个 sheet 的时序问题）。
enum SourceImportFlow {
    case paste
    case preview(SourceImportPreview)

    var isPaste: Bool {
        if case .paste = self { return true }
        return false
    }
}

/// 编辑器 sheet 的目标：`source == nil` 表示新建。
struct EditorTarget: Identifiable {
    let id = UUID()
    let source: BookSource?
}

/// 导出 sheet 的内容。
struct ExportSheetModel: Identifiable {
    let id = UUID()
    let title: String
    let fileName: String
    let text: String
}

/// 书源测试报告 sheet 的内容。
struct TestReportSheetModel: Identifiable {
    let id = UUID()
    let sourceName: String
    let report: SourceTestReport
}

/// 书源管理页的视图模型：所有数据库操作都经由 `BookSourceRepository`，这里只维护界面状态。
/// M1 数据量很小（SQLite 本地同步读写为毫秒级），操作在调用处同步完成；重活（网络/解析）在 M2 之后放后台。
final class SourcesViewModel: ObservableObject {

    @Published private(set) var rows: [SourceRowModel] = []
    @Published var notice: String?
    @Published var isFileImporterPresented = false
    @Published var isImportSheetPresented = false
    @Published private(set) var importFlow: SourceImportFlow = .paste
    @Published var importErrorMessage: String?
    @Published var editorTarget: EditorTarget?
    @Published var exportSheet: ExportSheetModel?
    @Published var pendingDelete: BookSource?
    /// 正在测试的书源 id（nil 表示当前没有测试在跑）。
    @Published private(set) var testingSourceID: String?
    /// 测试完成后的报告 sheet。
    @Published var testReport: TestReportSheetModel?

    private var repository: BookSourceRepository?

    func attach(_ repository: BookSourceRepository?) {
        self.repository = repository
    }

    var summaryText: String {
        let enabledCount = rows.filter { $0.enabled }.count
        return "共 \(rows.count) 个书源，\(enabledCount) 个已启用"
    }

    // MARK: - 列表

    func reload() {
        guard let repository else {
            rows = []
            return
        }
        do {
            let sources = try repository.fetchAll()
            rows = sources.map(Self.rowModel(for:))
        } catch {
            notice = SourceDisplay.errorText(error)
        }
    }

    private static func rowModel(for source: BookSource) -> SourceRowModel {
        let document = SourceDisplay.document(from: source)
        let engines = document.map { SourceDisplay.engines(of: $0) } ?? []
        return SourceRowModel(
            source: source,
            host: SourceDisplay.host(of: source.baseURL),
            enginesText: engines.isEmpty ? "—" : engines.joined(separator: " / "),
            usesXPath: document?.usesXPath ?? false,
            charsetText: SourceDisplay.charsetText(source.charset),
            queryCharsetText: source.queryCharset.map(SourceDisplay.keywordCharsetText)
        )
    }

    // MARK: - 启用 / 停用

    func setEnabled(id: String, enabled: Bool) {
        guard let repository else { return }
        do {
            try repository.setEnabled(id: id, enabled: enabled, now: Date().timeIntervalSince1970)
        } catch {
            notice = SourceDisplay.errorText(error)
        }
        reload()
    }

    // MARK: - 删除

    func requestDelete(_ source: BookSource) {
        pendingDelete = source
    }

    func cancelDelete() {
        pendingDelete = nil
    }

    func confirmDelete() {
        guard let target = pendingDelete else { return }
        pendingDelete = nil
        guard let repository else { return }
        do {
            let removed = try repository.delete(id: target.id)
            reload()
            notice = removed
                ? "已删除书源「\(target.name)」。已加入书架的书会保留。"
                : "书源「\(target.name)」已不存在。"
        } catch {
            notice = SourceDisplay.errorText(error)
            reload()
        }
    }

    // MARK: - 新建 / 编辑

    func beginCreate() {
        editorTarget = EditorTarget(source: nil)
    }

    func beginEdit(_ source: BookSource) {
        editorTarget = EditorTarget(source: source)
    }

    func editorDidSave(_ saved: BookSource) {
        editorTarget = nil
        reload()
        notice = "已保存书源「\(saved.name)」。"
    }

    // MARK: - 测试（M2）

    /// 运行书源测试（四阶段：搜索 → 详情 → 目录 → 第一章正文），把结果写回书源的测试字段后弹出报告。
    ///
    /// 只更新 `last_tested_at` / `last_test_ok` / `last_error`，不写 Book / Chapter / Cache，不改 `enabled`。
    /// 网络与解析在引擎内部脱离主线程执行；本方法在主 actor 上更新界面状态。
    @MainActor
    func runTest(for source: BookSource, tester: SourceTester?, repository: BookSourceRepository?) async {
        guard let tester, let repository else {
            notice = "书源引擎或本地数据不可用，无法测试。"
            return
        }
        guard testingSourceID == nil else {
            notice = "正在测试另一个书源，请稍候。"
            return
        }
        testingSourceID = source.id
        let report = try? await tester.testAndRecord(
            source: source,
            in: repository,
            keyword: SourceTester.defaultKeyword,
            now: Date().timeIntervalSince1970
        )
        testingSourceID = nil
        reload()
        if let report {
            testReport = TestReportSheetModel(sourceName: source.name, report: report)
        } else {
            notice = "写入测试结果失败，请重试。"
        }
    }

    // MARK: - 导入

    func beginPasteImport() {
        importErrorMessage = nil
        importFlow = .paste
        isImportSheetPresented = true
    }

    /// 从文件读取的数据进入预览（文件选择器回调里调用）。
    func beginImport(data: Data) {
        guard let repository else {
            notice = "本地数据不可用，无法导入。"
            return
        }
        importErrorMessage = nil
        do {
            let preview = try repository.previewImport(data: data)
            importFlow = .preview(preview)
            isImportSheetPresented = true
        } catch {
            notice = SourceDisplay.errorText(error)
        }
    }

    /// 粘贴文本校验并进入预览。
    func inspectImport(jsonText: String) {
        guard let repository else {
            importErrorMessage = "本地数据不可用，无法校验。"
            return
        }
        importErrorMessage = nil
        do {
            let preview = try repository.previewImport(jsonText: jsonText)
            importFlow = .preview(preview)
        } catch {
            importErrorMessage = SourceDisplay.errorText(error)
        }
    }

    func closeImportSheet() {
        isImportSheetPresented = false
        importErrorMessage = nil
        importFlow = .paste
    }

    func confirmImport(replaceExisting: Bool, preview: SourceImportPreview) {
        guard let repository else {
            importErrorMessage = "本地数据不可用，无法导入。"
            return
        }
        do {
            let result = try repository.importSources(
                from: preview,
                replaceExisting: replaceExisting,
                now: Date().timeIntervalSince1970
            )
            closeImportSheet()
            reload()
            notice = Self.importSummary(result)
        } catch {
            importErrorMessage = SourceDisplay.errorText(error)
        }
    }

    static func importSummary(_ result: SourceImportResult) -> String {
        var parts: [String] = []
        if !result.insertedIDs.isEmpty {
            parts.append("新增 \(result.insertedIDs.count) 个")
        }
        if !result.replacedIDs.isEmpty {
            parts.append("替换 \(result.replacedIDs.count) 个")
        }
        let detail = parts.isEmpty ? "没有变更" : parts.joined(separator: "，")
        return "已导入书源：\(detail)。"
    }

    // MARK: - 导出

    func exportSingle(_ source: BookSource) {
        guard let repository else {
            notice = "本地数据不可用，无法导出。"
            return
        }
        do {
            let text = try repository.exportJSON(id: source.id)
            exportSheet = ExportSheetModel(title: "导出书源", fileName: "\(source.id).json", text: text)
        } catch {
            notice = SourceDisplay.errorText(error)
        }
    }

    func exportAll() {
        guard let repository else {
            notice = "本地数据不可用，无法导出。"
            return
        }
        do {
            let text = try repository.exportAllJSON(exportedAt: SourceArchive.exportedAtString(from: Date()))
            exportSheet = ExportSheetModel(title: "导出全部书源", fileName: "novelreader-sources.json", text: text)
        } catch {
            notice = SourceDisplay.errorText(error)
        }
    }

    // MARK: - 文件选择回调

    func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            notice = "选择文件失败：\(SourceDisplay.errorText(error))"
        case .success(let urls):
            guard let url = urls.first else { return }
            let didStart = url.startAccessingSecurityScopedResource()
            defer {
                if didStart {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let data = try Data(contentsOf: url)
                beginImport(data: data)
            } catch {
                notice = "读取文件失败：\(SourceDisplay.errorText(error))"
            }
        }
    }
}
