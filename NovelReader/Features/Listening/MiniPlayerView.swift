import SwiftUI
import UIKit

/// 迷你播放器（M4 / 设计方案 4.2）：由 `RootView` 通过 `.safeAreaInset(edge: .bottom)` 叠加在 Tab 栏上方，
/// 有听书会话（播放 / 暂停 / 加载 / 失败 / 听完 / 启动恢复的暂停态）时显示。点左侧打开全屏播放器。
struct MiniPlayerView: View {

    @EnvironmentObject private var tts: TTSController
    @EnvironmentObject private var environment: AppEnvironment

    /// 点击迷你播放器主体（打开全屏播放器）。
    var onTap: () -> Void

    private var coverImage: UIImage? {
        tts.book?.coverPath.flatMap { environment.coverStore.loadImage(fileName: $0) }
    }

    private var primaryIcon: String {
        switch tts.state {
        case .playing, .loading:
            return "pause.fill"
        case .failed:
            return "arrow.clockwise"
        case .finishedBook:
            return "arrow.counterclockwise"
        default:
            return "play.fill"
        }
    }

    private var primaryLabel: String {
        switch tts.state {
        case .playing, .loading:
            return "暂停"
        case .failed:
            return "重试"
        case .finishedBook:
            return "重新播放"
        default:
            return "播放"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onTap) {
                HStack(spacing: 10) {
                    thumbnail
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tts.book?.title ?? "未在播放")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开播放器：\(tts.book?.title ?? "")，\(tts.statusText)")

            Button {
                tts.primaryAction()
            } label: {
                Image(systemName: primaryIcon)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(primaryLabel)

            Button {
                tts.stop()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 38)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("停止听书")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5)
        )
        .overlay(alignment: .bottomLeading) {
            GeometryReader { geometry in
                Capsule()
                    .fill(AppTheme.accent.opacity(0.85))
                    .frame(width: max(0, min(1, tts.progress)) * geometry.size.width, height: 2)
            }
            .frame(height: 2)
            .padding(.horizontal, 12)
            .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
    }

    private var subtitle: String {
        if let failure = tts.failure {
            return "\(failure.title) · 点右侧按钮重试"
        }
        let chapter = tts.currentChapterTitle
        let status = tts.statusText
        if chapter.isEmpty {
            return status
        }
        return "\(chapter) · \(status)"
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let image = coverImage {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 36, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
                .frame(width: 36, height: 46)
                .overlay(
                    Image(systemName: tts.isPlaying ? "waveform" : "book.closed")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.accent)
                )
        }
    }
}
