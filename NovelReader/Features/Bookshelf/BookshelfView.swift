import SwiftUI
import NovelKit

/// 书架页（M1 只做空态引导；书架列表、阅读进度与阅读器在 M3 接入）。
struct BookshelfView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @State private var bookCount = 0

    var body: some View {
        NavigationStack {
            Group {
                if bookCount > 0 {
                    List {
                        Section {
                            Label("书架里有 \(bookCount) 本书", systemImage: "books.vertical.fill")
                            Text("书架列表与阅读入口将在 M3 接入。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ErrorStateView(
                        title: "书架还是空的",
                        message: "先在「书源」页导入并启用书源；搜索、加入书架与阅读会在 M2 / M3 接入。",
                        systemImage: "books.vertical"
                    )
                }
            }
            .navigationTitle("书架")
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        bookCount = (try? environment.books?.count()) ?? 0
    }
}
