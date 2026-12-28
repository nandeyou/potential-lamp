import SwiftUI

/// 书源管理页（M1 批次 5 占位；批次 6 接入：列表、启停、导入/导出、JSON 编辑与预览）。
struct SourceListView: View {

    var body: some View {
        NavigationStack {
            ErrorStateView(
                title: "书源管理即将接入",
                message: "本页在批次 6 接入：书源列表、启停开关、导入/导出与 JSON 编辑。",
                systemImage: "square.stack.3d.up"
            )
            .navigationTitle("书源")
        }
    }
}
