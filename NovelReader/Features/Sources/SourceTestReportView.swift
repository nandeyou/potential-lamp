import SwiftUI
import NovelKit

/// 书源测试报告页（设计方案 3.7 / M2）：四阶段（搜索 / 详情 / 目录 / 正文）的结果、耗时、失败原因与可操作建议。
///
/// 报告只展示；写库由 `SourcesViewModel.runTest` 通过 `SourceTester.testAndRecord` 完成，且只更新书源的测试字段。
struct SourceTestReportView: View {

    let sheet: TestReportSheetModel
    @Environment(\.dismiss) private var dismiss

    private var report: SourceTestReport { sheet.report }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    summaryRow
                } header: {
                    Text(sheet.sourceName)
                }

                Section("四阶段报告") {
                    ForEach(report.steps) { step in
                        StepReportRow(step: step)
                    }
                }

                Section {
                    Text("测试会用示例关键词依次请求：搜索 → 第一条结果详情 → 目录 → 第一章正文，最多 4 次请求（含重试），全部经过同一限速器。测试结果只更新书源的“上次测试时间 / 是否通过 / 错误摘要”，不会写入书架、章节或缓存，也不会改变启用状态。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("书源测试报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var summaryRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: report.passed ? "checkmark.seal.fill" : "xmark.octagon.fill")
                .font(.title)
                .foregroundStyle(report.passed ? Color.green : Color.red)
            VStack(alignment: .leading, spacing: 4) {
                Text(report.passed ? "测试通过" : "测试未通过")
                    .font(.headline)
                Text("关键词“\(report.keyword)”，共请求 \(report.requestCount) 次，耗时 \(report.durationMs) ms")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let failed = report.failedStage {
                    Text("失败阶段：\(failed.title)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 单阶段行

private struct StepReportRow: View {

    let step: SourceTestStep

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(iconColor)
                Text("\(step.stage.title) · \(statusText)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if step.status != .skipped {
                    Text("\(step.durationMs) ms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if step.status == .failed {
                if let errorText = step.errorText {
                    Text("原因：\(errorText)")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(step.summary)
                    .font(.footnote)
                    .foregroundStyle(step.status == .passed ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let suggestion = step.suggestion {
                Label(suggestion, systemImage: "lightbulb")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private var iconName: String {
        switch step.status {
        case .passed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.octagon.fill"
        case .skipped:
            return "minus.circle"
        }
    }

    private var iconColor: Color {
        switch step.status {
        case .passed:
            return .green
        case .failed:
            return .red
        case .skipped:
            return .secondary
        }
    }

    private var statusText: String {
        switch step.status {
        case .passed:
            return "通过"
        case .failed:
            return "失败"
        case .skipped:
            return "未执行"
        }
    }
}
