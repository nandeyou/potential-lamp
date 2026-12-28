import SwiftUI
import NovelKit

/// 导入流程 sheet：粘贴 JSON → 校验并预览 → 导入（或在冲突时选择替换 / 取消）。
struct ImportFlowSheet: View {

    @EnvironmentObject private var model: SourcesViewModel
    @State private var pastedText = ""

    var body: some View {
        NavigationStack {
            Group {
                switch model.importFlow {
                case .paste:
                    pasteStep
                case .preview(let preview):
                    previewStep(preview)
                }
            }
            .navigationTitle(model.importFlow.isPaste ? "粘贴 JSON 导入" : "导入预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { model.closeImportSheet() }
                }
            }
        }
    }

    // MARK: - 第一步：粘贴

    private var pasteStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("支持单个书源对象、批量包 {\"format\":\"novelreader.sources\",\"version\":1,\"sources\":[…]}，或「阅读（Legado）」书源备份 JSON（自动适配可支持的子集，跳过的条目会列出原因）。先校验并预览，确认后才会写入本地数据库。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = model.importErrorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $pastedText)
                .font(.system(.footnote, design: .monospaced))
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color(uiColor: .separator), lineWidth: 0.5)
                )
            Button {
                model.inspectImport(jsonText: pastedText)
            } label: {
                Label("校验并预览", systemImage: "checkmark.shield")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text("书源由你自行提供；请只导入你有权访问的公开内容对应的规则。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(AppTheme.pagePadding)
    }

    // MARK: - 第二步：预览

    @ViewBuilder
    private func previewStep(_ preview: SourceImportPreview) -> some View {
        List {
            if preview.adaptedFromLegado {
                Section {
                    Text("已识别为「阅读（Legado）」书源备份：可适配 \(preview.sources.count) 个，跳过 \(preview.skipped.count) 个。")
                        .font(.subheadline)
                    Text("只适配 NovelReader v1 子集（GET + CSS / Regex / JSONPath，无 JavaScript、POST、登录态）；需要这些能力的书源会被跳过，不会写入。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("Legado 备份适配")
                }
            }

            if !preview.skipped.isEmpty {
                Section {
                    ForEach(Array(preview.skipped.prefix(80).enumerated()), id: \.offset) { pair in
                        skippedRow(pair.element)
                    }
                    if preview.skipped.count > 80 {
                        Text("另有 \(preview.skipped.count - 80) 个跳过条目未在此显示。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("已跳过：共 \(preview.skipped.count) 个")
                } footer: {
                    Text("跳过原因：规则使用了 v1 不支持的能力（JavaScript、XPath、POST、登录态、组合选择器等）或缺少必填规则；被跳过的条目不会写入数据库。")
                }
            }

            if !preview.isValid {
                Section {
                    ForEach(Array(preview.issues.enumerated()), id: \.offset) { pair in
                        issueRow(pair.element)
                    }
                } header: {
                    Text(preview.adaptedFromLegado ? "无法导入" : "校验未通过：共 \(preview.issues.count) 处")
                } footer: {
                    Text(preview.isBatch
                         ? "批量包中任一项失败则整批不写入；请修正后重新导入。"
                         : "校验未通过的书源不会写入；请修正后重新导入。")
                }
            }

            if !preview.sources.isEmpty {
                Section {
                    ForEach(preview.sources, id: \.document.id) { source in
                        NormalizedSourceSummaryRow(
                            document: source.document,
                            isExisting: preview.conflictingIDs.contains(source.document.id)
                        )
                    }
                } header: {
                    Text(preview.adaptedFromLegado
                         ? "已适配 \(preview.sources.count) 个书源"
                         : (preview.isBatch ? "将导入 \(preview.sources.count) 个书源（批量包）" : "将导入 1 个书源"))
                }
            }

            if preview.isValid && preview.hasConflicts {
                Section {
                    Text("以下 id 已存在：\(preview.conflictingIDs.joined(separator: "、"))")
                        .font(.subheadline)
                    Text("继续导入会覆盖同 id 书源的全部规则（保留原有的 created_at，测试结果清空）；已加入书架的书不受影响，source_id 仍指向这个书源。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("id 冲突：需要你选择「替换」或「取消」")
                }
            }

            Section {
                if let error = model.importErrorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if preview.isValid {
                    if preview.hasConflicts {
                        Button("替换已有（\(preview.conflictingIDs.count) 个）并导入") {
                            model.confirmImport(replaceExisting: true, preview: preview)
                        }
                        Button("取消，不导入") {
                            model.closeImportSheet()
                        }
                    } else {
                        Button("导入 \(preview.sources.count) 个书源") {
                            model.confirmImport(replaceExisting: false, preview: preview)
                        }
                    }
                } else {
                    Button("关闭") {
                        model.closeImportSheet()
                    }
                }
            } footer: {
                Text(preview.adaptedFromLegado
                     ? "导入只写本地数据库，不会发起任何网络请求；被跳过的条目不会写入。"
                     : "导入只写本地数据库，不会发起任何网络请求。")
            }
        }
    }

    private func skippedRow(_ skip: SourceImportSkip) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(skip.name.map { "第 \(skip.index + 1) 项 · \($0)" } ?? "第 \(skip.index + 1) 项")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Text(skip.reason)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func issueRow(_ issue: SourceImportIssue) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(issueTitle(issue))
                .font(.subheadline.weight(.medium))
            Text("位置：\(issue.pointer.isEmpty ? "（根）" : issue.pointer)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(issue.message)
                .font(.footnote)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func issueTitle(_ issue: SourceImportIssue) -> String {
        if let index = issue.index {
            if let id = issue.id {
                return "第 \(index + 1) 项 · id：\(id)"
            }
            return "第 \(index + 1) 项"
        }
        if let id = issue.id {
            return "书源 id：\(id)"
        }
        return "导入内容"
    }
}

/// 预览里单个规范化书源的摘要行。
private struct NormalizedSourceSummaryRow: View {

    let document: BookSourceDocument
    let isExisting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(document.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if isExisting {
                    badge("已存在", color: .orange)
                }
                if document.usesXPath {
                    badge("含 XPath", color: .purple)
                }
            }
            Text("\(document.id) · \(SourceDisplay.host(of: document.baseUrl)) · \(SourceDisplay.charsetText(document.charset))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text("引擎：\(SourceDisplay.engines(of: document).joined(separator: " / ")) · \(document.enabled ? "启用" : "停用") · \(document.rules.content.clean.count) 条清理规则")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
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
