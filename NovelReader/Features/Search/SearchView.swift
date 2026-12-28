import SwiftUI

/// 搜索页占位（M2 接入跨书源聚合搜索、每源状态与结果列表）。
struct SearchView: View {

    var body: some View {
        NavigationStack {
            ErrorStateView(
                title: "搜索将在 M2 提供",
                message: "M1 阶段 App 不发起任何网络请求。导入并启用书源后，M2 起可跨书源搜索、查看详情与目录。",
                systemImage: "magnifyingglass"
            )
            .navigationTitle("搜索")
        }
    }
}
