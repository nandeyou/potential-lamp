import SwiftUI
import NovelKit

/// 目录页（M3 / 设计方案 TO-01–TO-05；M4 接入听书）：章节列表（序号、标题、缓存标记）、点击跳转阅读、
/// 章尾“听”（从本章开头朗读）、刷新目录（按 URL 保留章节 ID 与缓存；听书播放中禁用刷新）。
struct ChapterListView: View {

    @ObservedObject var model: ReaderViewModel
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var tts: TTSController
    @Environment(\.dismiss) private var dismiss
    @State private var showRefreshConfirm = false

    /// 听书正在播放 / 加载当前这本书（此时禁用“刷新目录”，避免目录与朗读队列不一致）。
    private var ttsSpeakingThisBook: Bool {
        guard let bookID = model.book?.id, let listeningBookID = tts.book?.id else { return false }
        return listeningBookID == bookID && tts.isActivelySpeaking
    }

    /// 目录行“听”按钮的标记：当前正在朗读的章节。
    private func isListeningChapter(_ chapter: Chapter) -> Bool {
        guard let bookID = model.book?.id, tts.book?.id == bookID, tts.state != .idle else { return false }
        return tts.currentChapterID == chapter.id
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.chapters, id: \.id) { chapter in
                        Button {
                            jump(to: chapter)
                        } label: {
                            ChapterRowView(
                                chapter: chapter,
                                isCurrent: chapter.id == model.currentChapterID,
                                isListening: isListeningChapter(chapter)
                            )
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                listen(from: chapter)
                            } label: {
                                Label("听", systemImage: "speaker.wave.2")
                            }
                            .tint(.orange)
                        }
                    }
                } header: {
                    Text("共 \(model.chapters.count) 章 · 当前第 \(model.chapterNumber) 章")
                } footer: {
                    Text("点章节跳转到该章开头（听书播放中会先暂停听书）；左滑“听”从本章开头开始朗读。听书播放中不能刷新目录，暂停后可刷新，恢复播放时会按新目录校正位置。刷新目录会按 URL 保留已有章节与缓存，并移除已消失章节。")
                }
            }
            .listStyle(.plain)
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if model.isRefreshingTOC {
                        ProgressView()
                    } else {
                        Button {
                            showRefreshConfirm = true
                        } label: {
                            Label("刷新目录", systemImage: "arrow.clockwise")
                        }
                        .disabled(ttsSpeakingThisBook)
                        .accessibilityLabel("刷新目录")
                    }
                }
            }
            .confirmationDialog("刷新目录？", isPresented: $showRefreshConfirm, titleVisibility: .visible) {
                Button("刷新目录") {
                    Task { await model.refreshTOC() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将重新拉取目录：按 URL 保留已有章节与缓存，移除新旧目录中已消失的章节；若当前阅读章节被移除，会回退到最近章节。听书播放中无法刷新，请先暂停。")
            }
        }
    }

    private func jump(to chapter: Chapter) {
        dismiss()
        if let index = model.chapters.firstIndex(where: { $0.id == chapter.id }) {
            model.goToChapter(at: index)
        }
    }

    /// 章尾“听”：从本章章首开始朗读（先暂停正在进行的听书并落盘）。
    private func listen(from chapter: Chapter) {
        guard let book = model.book else { return }
        dismiss()
        Task {
            await tts.pauseForNavigation()
            await tts.listenFromChapterStart(bookID: book.id, chapterID: chapter.id)
        }
    }
}

/// 目录行：序号、标题、缓存标记（已缓存 / 失败 / 未缓存）、“在读”与“在听”标记。
struct ChapterRowView: View {

    let chapter: Chapter
    let isCurrent: Bool
    var isListening: Bool = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(chapter.index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 32, alignment: .trailing)
            Text(chapter.title)
                .font(isCurrent ? .subheadline.weight(.semibold) : .subheadline)
                .foregroundStyle(isCurrent ? AppTheme.accent : Color.primary)
                .lineLimit(2)
            Spacer(minLength: 0)
            if isListening {
                Label("在听", systemImage: "speaker.wave.2.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
            if isCurrent {
                Text("在读")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(AppTheme.accent.opacity(0.12), in: Capsule())
            }
            cacheBadge
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("第\(chapter.index + 1)章 \(chapter.title)，\(cacheAccessibilityText)\(isCurrent ? "，当前在读" : "")\(isListening ? "，正在听" : "")")
    }

    @ViewBuilder
    private var cacheBadge: some View {
        switch chapter.cacheState {
        case .cached:
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("已缓存")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("上次拉取失败")
        case .none:
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
                .accessibilityLabel("未缓存")
        }
    }

    private var cacheAccessibilityText: String {
        switch chapter.cacheState {
        case .cached:
            return "已缓存"
        case .failed:
            return "上次拉取失败"
        case .none:
            return "未缓存"
        }
    }
}
