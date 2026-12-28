import SwiftUI
import UIKit
import NovelKit

/// 全屏播放器（M4 / 设计方案 4.2 / 4.9 / 4.10）：封面、书名、章节名、状态、估算进度、
/// 上一章 / 播放暂停 / 下一章、语速 0.5x–2.0x、音色、自动下一章、定时 15/30/60、停止、失败重试。
struct NowPlayingView: View {

    @EnvironmentObject private var tts: TTSController
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    /// 拖动中的语速（松手后提交给控制器；nil 表示显示控制器当前值）。
    @State private var draggingRate: Double?

    private var displayedRate: Double { draggingRate ?? tts.rate }

    private var coverImage: UIImage? {
        tts.book?.coverPath.flatMap { environment.coverStore.loadImage(fileName: $0) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    progressSection
                    failureSection
                    transport
                    rateSection
                    optionsSection
                    stopButton
                    complianceNote
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("正在播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert(
                "提示",
                isPresented: Binding(
                    get: { tts.notice != nil },
                    set: { presented in
                        if !presented { tts.clearNotice() }
                    }
                ),
                presenting: tts.notice
            ) { _ in
                Button("知道了", role: .cancel) {}
            } message: { text in
                Text(text)
            }
        }
        .onAppear {
            tts.refreshVoiceOptions()
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 14) {
            ZStack {
                if let image = coverImage {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    LinearGradient(
                        colors: [AppTheme.accent.opacity(0.8), AppTheme.accent.opacity(0.35)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .frame(width: 150, height: 200)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
            .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(tts.book?.title ?? "未在播放")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(tts.currentChapterTitle.isEmpty ? "—" : tts.currentChapterTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if let album = albumText {
                    Text(album)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var albumText: String? {
        guard let book = tts.book else { return nil }
        let author = (book.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return author.isEmpty ? book.sourceName : author
    }

    // MARK: - 状态与估算进度

    private var progressSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text(tts.statusText)
                    .font(.footnote.weight(.medium))
                Spacer()
                if let remaining = SleepTimer.remainingText(tts.sleepTimerRemaining) {
                    Label("定时剩余 \(remaining)", systemImage: "timer")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: min(max(tts.progress, 0), 1))
                .tint(AppTheme.accent)
            HStack {
                Text(Self.timeText(tts.estimatedElapsed))
                Spacer()
                Text(segmentText)
                Spacer()
                Text(Self.timeText(tts.estimatedDuration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            Text("进度与时长均为估算值（系统语音无法精确 seek，暂停后继续可能重复当前句）；锁屏进度条不可拖动。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .cardStyle()
    }

    private var segmentText: String {
        guard tts.segmentCount > 0 else { return "尚未加载正文" }
        let current = min(tts.segmentIndex + 1, tts.segmentCount)
        return "第 \(current) / \(tts.segmentCount) 段"
    }

    // MARK: - 失败 / 听完

    @ViewBuilder
    private var failureSection: some View {
        if let failure = tts.failure {
            VStack(alignment: .leading, spacing: 10) {
                Label(failure.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(failure.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试") {
                    tts.retry()
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
        if tts.state == .finishedBook {
            VStack(alignment: .leading, spacing: 6) {
                Label("已听完本书", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
                Text("进度已记为 100%。可在目录或书架重新选章开始听书。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
    }

    // MARK: - 播放控制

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

    private var transport: some View {
        VStack(spacing: 10) {
            HStack(spacing: 32) {
                Button {
                    tts.previousChapter()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title2)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .disabled(!tts.canGoPrevious)
                .accessibilityLabel("上一章")

                Button {
                    tts.primaryAction()
                } label: {
                    Image(systemName: primaryIcon)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 66, height: 66)
                        .background(AppTheme.accent, in: Circle())
                }
                .accessibilityLabel(primaryLabel)

                Button {
                    tts.nextChapter()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title2)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .disabled(!tts.canGoNext)
                .accessibilityLabel("下一章")
            }
            .frame(maxWidth: .infinity)
            Text("上一章 / 下一章总是从目标章开头开始；暂停中切章只更新位置不出声。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - 语速

    private var rateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("语速")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(SpeechRateMapper.multiplierText(displayedRate))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { displayedRate },
                    set: { draggingRate = $0 }
                ),
                in: SpeechRateMapper.minMultiplier...SpeechRateMapper.maxMultiplier,
                step: SpeechRateMapper.multiplierStep,
                onEditingChanged: { editing in
                    guard !editing else { return }
                    if let pending = draggingRate {
                        tts.setRate(pending)
                    }
                    draggingRate = nil
                }
            )
            .accessibilityLabel("语速")
            .accessibilityValue(SpeechRateMapper.multiplierText(displayedRate))
            HStack {
                Text("0.5x（慢）")
                Spacer()
                Text("2.0x（快）")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            Text("松手后生效：播放中会从当前段开头用新语速重读；暂停中只保存，下次播放生效。不同系统音色的实际语速略有差异。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    // MARK: - 音色 / 自动下一章 / 定时

    private var optionsSection: some View {
        VStack(spacing: 0) {
            NavigationLink {
                VoicePickerView()
            } label: {
                optionRow(
                    title: "音色",
                    value: tts.voiceName.isEmpty ? "无可用中文音色" : tts.voiceName,
                    showChevron: true
                )
            }
            .buttonStyle(.plain)
            Divider()
            Toggle(isOn: Binding(
                get: { tts.autoNext },
                set: { tts.setAutoNext($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动下一章")
                        .font(.subheadline)
                    Text("本章读完自动进入下一章；关闭后停在章末暂停。接近章末会自动预取下一章。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 10)
            Divider()
            sleepTimerRow
        }
        .padding(.horizontal, 14)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
        )
    }

    private func optionRow(title: String, value: String, showChevron: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var sleepTimerRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("定时停止")
                    .font(.subheadline)
                Spacer()
                if let remaining = SleepTimer.remainingText(tts.sleepTimerRemaining) {
                    Text("剩余 \(remaining)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("关闭")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([15, 30, 60], id: \.self) { minutes in
                        Button("\(minutes) 分钟") {
                            tts.setSleepTimer(minutes: minutes)
                        }
                        .buttonStyle(.bordered)
                        .font(.footnote)
                    }
                    Button("关闭") {
                        tts.setSleepTimer(minutes: nil)
                    }
                    .buttonStyle(.bordered)
                    .font(.footnote)
                }
                .padding(.vertical, 2)
            }
            Text("按壁钟计时；暂停时计时继续走，到点后自动暂停且不会自动恢复播放；重新选择会替换旧计时。App 被杀后计时不恢复。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 10)
    }

    // MARK: - 停止与说明

    private var stopButton: some View {
        Button(role: .destructive) {
            tts.stop()
        } label: {
            Label("停止听书", systemImage: "stop.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("停止听书并清除锁屏信息")
    }

    private var complianceNote: some View {
        Text("听书只使用系统语音（不联网 TTS），不合成或导出音频文件；后台与锁屏播放由系统音频会话支持。本应用不绕过付费、DRM、登录或验证码。")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let minutes = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", minutes, secs)
    }
}

/// 音色选择页（设计方案 4.9）：只列系统已安装的中文音色；无中文音色时说明系统设置路径。
struct VoicePickerView: View {

    @EnvironmentObject private var tts: TTSController

    var body: some View {
        List {
            if tts.voiceOptions.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("没有检测到系统中文语音", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("请到 设置 → 辅助功能 → 朗读内容 → 声音 → 中文 下载系统音色后回到本页重试。应用不会退回英文朗读，也不提供购买 / 下载音色引导。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            } else {
                Section {
                    ForEach(tts.voiceOptions) { option in
                        Button {
                            tts.selectVoice(option)
                        } label: {
                            row(option)
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("只列出系统已安装的中文语音（zh-CN 优先）。播放中切换会从当前段开头用新音色重读；暂停中只保存。音色由系统设置管理，本应用不引导下载。")
                }
            }
        }
        .navigationTitle("音色")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            tts.refreshVoiceOptions()
        }
    }

    private func row(_ option: VoiceOption) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(option.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text("\(option.languageText) · \(option.qualityText) · \(option.id)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if tts.effectiveVoiceID == option.id {
                Image(systemName: "checkmark")
                    .foregroundStyle(AppTheme.accent)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }
}
