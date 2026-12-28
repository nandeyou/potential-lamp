import SwiftUI
import NovelKit

/// 书源编辑器：直接编辑原始 JSON，按「校验」看 L1/L2 结果（错误带 JSON Pointer），按「保存」写入数据库。
/// - 新建：按 JSON 里的 `enabled` 决定启用状态；
/// - 编辑已有书源：不改变当前启用状态（启停以列表页开关为准），其余字段以 JSON 为准。
struct SourceEditorView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    let existing: BookSource?
    let onSaved: (BookSource) -> Void

    @State private var text: String
    @State private var checkState: CheckState = .idle
    @State private var isWorking = false

    init(existing: BookSource?, onSaved: @escaping (BookSource) -> Void) {
        self.existing = existing
        self.onSaved = onSaved
        let initial = existing.map { SourceDisplay.prettyJSON($0.rawJSON) } ?? SourceDisplay.newSourceTemplate
        _text = State(initialValue: initial)
    }

    enum CheckState: Equatable {
        case idle
        case passed(String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                statusBar
                Divider()
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .disabled(isWorking)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
            .navigationTitle(existing == nil ? "新建书源" : "编辑书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isWorking)
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button("格式化") { formatText() }
                        .disabled(isWorking)
                    Button("校验") { validateOnly() }
                        .disabled(isWorking)
                    Button("保存") { save() }
                        .disabled(isWorking || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                footer
            }
        }
    }

    // MARK: - 校验状态栏

    @ViewBuilder
    private var statusBar: some View {
        switch checkState {
        case .idle:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "info.circle")
                Text("编辑原始 JSON；「校验」按 Schema 与语义规则检查（错误会带 JSON Pointer），「保存」前会自动再校验一次。")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        case .passed(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                Text(message)
            }
            .font(.footnote)
            .foregroundStyle(.green)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        case .failed(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "xmark.octagon.fill")
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(existing == nil
                 ? "新建书源：保存后按 JSON 里的 enabled 决定是否启用。"
                 : "编辑已有书源：保存不会改变当前启用状态（以列表页开关为准）。")
            Text("仅保存你有权访问的公开内容对应的规则；http:// 书源默认被拒绝（严格 HTTPS）。")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - 动作

    /// 校验 + 规范化，得到可入库的 `BookSource`（不写库）。
    private func prepareDraft() throws -> BookSource {
        try SourceNormalizer.prepare(
            jsonText: text,
            now: Date().timeIntervalSince1970,
            enabled: existing?.enabled
        )
    }

    private func formatText() {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            checkState = .failed("JSON 语法无法解析，未格式化。")
            return
        }
        if let pretty = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ), let string = String(data: pretty, encoding: .utf8) {
            text = string
            if case .failed = checkState {
                checkState = .idle
            }
        }
    }

    private func validateOnly() {
        do {
            let draft = try prepareDraft()
            let usesXPath = SourceDisplay.document(from: draft)?.usesXPath ?? false
            var message = "校验通过：\(draft.name)（\(draft.id)）"
            if usesXPath {
                message += " · 规则使用了 xpath（M2 起才会实际执行，M1 仅保存）"
            }
            checkState = .passed(message)
        } catch {
            checkState = .failed(SourceDisplay.errorText(error))
        }
    }

    private func save() {
        guard let repository = environment.bookSources else {
            checkState = .failed("本地数据不可用，无法保存。")
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let draft = try prepareDraft()
            let saved = try repository.upsert(draft)
            onSaved(saved)
            dismiss()
        } catch {
            checkState = .failed(SourceDisplay.errorText(error))
        }
    }
}
