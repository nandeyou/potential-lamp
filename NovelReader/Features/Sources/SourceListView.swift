import SwiftUI
import UIKit
import UniformTypeIdentifiers
import NovelKit

/// 书源管理页：列表（启停 / 编辑 / 测试 / 导出 / 删除）、新建、粘贴或从文件导入、导出全部。
/// M2 起每行可触发“测试”：用示例关键词走 搜索 → 详情 → 目录 → 第一章正文（最多 4 次请求），弹出四阶段报告；
/// 测试只更新书源的测试字段，不写书架 / 章节 / 缓存，不改启用状态。
struct SourceListView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var model = SourcesViewModel()

    var body: some View {
        NavigationStack {
            Group {
                if model.rows.isEmpty {
                    emptyState
                } else {
                    sourceList
                }
            }
            .navigationTitle("书源")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            model.beginCreate()
                        } label: {
                            Label("新建书源", systemImage: "plus")
                        }
                        Button {
                            model.beginPasteImport()
                        } label: {
                            Label("粘贴 JSON 导入", systemImage: "doc.on.clipboard")
                        }
                        Button {
                            model.isFileImporterPresented = true
                        } label: {
                            Label("从文件导入", systemImage: "folder")
                        }
                        Divider()
                        Button {
                            model.exportAll()
                        } label: {
                            Label("导出全部", systemImage: "square.and.arrow.up")
                        }
                        .disabled(model.rows.isEmpty)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("书源操作")
                }
            }
            .sheet(item: $model.editorTarget) { target in
                SourceEditorView(existing: target.source) { saved in
                    model.editorDidSave(saved)
                }
                .environmentObject(environment)
            }
            .sheet(isPresented: $model.isImportSheetPresented) {
                ImportFlowSheet()
                    .environmentObject(model)
                    .environmentObject(environment)
            }
            .sheet(item: $model.exportSheet) { sheet in
                SourceExportSheetView(sheet: sheet)
            }
            .sheet(item: $model.testReport) { sheet in
                SourceTestReportView(sheet: sheet)
            }
            .fileImporter(
                isPresented: $model.isFileImporterPresented,
                allowedContentTypes: [.json, .plainText],
                allowsMultipleSelection: false,
                onCompletion: model.handleFileImport
            )
            .confirmationDialog(
                deleteTitle,
                isPresented: Binding(
                    get: { model.pendingDelete != nil },
                    set: { presented in
                        if !presented {
                            model.cancelDelete()
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button("删除书源（保留已加入书架的书）", role: .destructive) {
                    model.confirmDelete()
                }
                Button("取消", role: .cancel) {
                    model.cancelDelete()
                }
            } message: {
                Text("删除后书源规则无法恢复；已加入书架的书会保留并显示“仅可读缓存”，章节、缓存、进度与历史不受影响。")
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
        .onAppear {
            model.attach(environment.bookSources)
            model.reload()
        }
    }

    private var deleteTitle: String {
        if let target = model.pendingDelete {
            return "删除书源「\(target.name)」？"
        }
        return "删除书源？"
    }

    // MARK: - 空态

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: 12) {
                ErrorStateView(
                    title: "还没有书源",
                    message: "书源是解析规则，App 不内置也不提供下载。你可以新建、粘贴 JSON 或从文件导入（也支持「阅读 / Legado」书源备份，自动适配可支持的子集并列出跳过原因）；格式见 docs/schema/book-source.example.json。",
                    systemImage: "square.stack.3d.up",
                    retryTitle: "粘贴 JSON 导入",
                    onRetry: { model.beginPasteImport() }
                )
                .frame(minHeight: 280)

                HStack(spacing: 12) {
                    Button {
                        model.isFileImporterPresented = true
                    } label: {
                        Label("从文件导入…", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        model.beginCreate()
                    } label: {
                        Label("新建书源", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                Divider().padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 6) {
                    Text("合规说明").font(.footnote.weight(.semibold))
                    ComplianceNoticeView()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.bottom, 24)
        }
    }

    // MARK: - 列表

    private var sourceList: some View {
        List {
            Section {
                ForEach(model.rows) { row in
                    SourceRowView(
                        row: row,
                        isTesting: model.testingSourceID == row.id,
                        onToggle: { model.setEnabled(id: row.id, enabled: $0) },
                        onEdit: { model.beginEdit(row.source) },
                        onTest: {
                            Task {
                                await model.runTest(
                                    for: row.source,
                                    tester: environment.sourceTester,
                                    repository: environment.bookSources
                                )
                            }
                        },
                        onExport: { model.exportSingle(row.source) },
                        onDelete: { model.requestDelete(row.source) }
                    )
                }
            } header: {
                Text(model.summaryText)
            } footer: {
                Text("点一行可编辑规则；长按或左滑可测试 / 导出 / 删除。测试会按书源规则请求 搜索 → 详情 → 目录 → 第一章正文（最多 4 次请求），只更新书源的测试字段，不写书架、章节或缓存；遇到登录 / 验证码 / 付费页面只提示原因，不做绕过。")
            }
        }
        .listStyle(.insetGrouped)
    }
}

// MARK: - 列表行

private struct SourceRowView: View {

    let row: SourceRowModel
    let isTesting: Bool
    let onToggle: (Bool) -> Void
    let onEdit: () -> Void
    let onTest: () -> Void
    let onExport: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(row.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if row.usesXPath {
                            badge("含 XPath", color: .orange)
                        }
                        if let test = row.lastTestText {
                            badge(test, color: row.source.lastTestOK == true ? .green : .red)
                        }
                    }
                    Text("\(row.source.id) · \(row.host)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        tag(row.enginesText)
                        tag(row.charsetText)
                        if let query = row.queryCharsetText {
                            tag("搜索编码 \(query)")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("编辑书源 \(row.name)")

            if isTesting {
                ProgressView()
                    .accessibilityLabel("正在测试 \(row.name)")
            }

            Toggle(
                "启用 \(row.name)",
                isOn: Binding(
                    get: { row.enabled },
                    set: { onToggle($0) }
                )
            )
            .labelsHidden()
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                onEdit()
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            Button {
                onTest()
            } label: {
                Label("测试", systemImage: "bolt.horizontal.circle")
            }
            .disabled(isTesting)
            Button {
                onExport()
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                onExport()
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .tint(.blue)
            Button {
                onTest()
            } label: {
                Label("测试", systemImage: "bolt.horizontal.circle")
            }
            .tint(.orange)
            .disabled(isTesting)
        }
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }
}

// MARK: - 导出结果 sheet

struct SourceExportSheetView: View {

    let sheet: ExportSheetModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("文件名：\(sheet.fileName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(sheet.text)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(
                    Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
                )
                Text("导出内容只包含书源规则本身（规范化 JSON，enabled 以当前开关为准）；分享前请确认对方可信。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(AppTheme.pagePadding)
            .navigationTitle(sheet.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = sheet.text
                        copied = true
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    ShareLink(item: sheet.text) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}
