import AVFoundation
import Foundation
import MediaPlayer
import NovelKit
import UIKit

/// 暂停原因（设计方案 4.4 的 `PlaybackState.paused(PauseReason)`）。
enum PauseReason: Equatable {
    /// 用户手动暂停。
    case user
    /// 定时到点。
    case timerFired
    /// 系统中断（来电 / Siri / 其他 App 抢占音频）。
    case interruption
    /// 旧音频设备断开（耳机拔出 / 蓝牙断开）：不自动恢复。
    case routeChanged
    /// 媒体服务重置后无法恢复。
    case mediaServicesReset
}

/// 听书失败分类（设计方案 4.10）。
enum TTSFailure: Equatable {
    /// 无可用中文音色。
    case noVoice
    /// 音频会话激活失败。
    case audioSession(String)
    /// 章节加载失败（首章 / 切章 / 自动下一章）；记录目标章与原因。
    case chapterLoad(chapterID: String, chapterTitle: String, message: String)
    /// 章节没有可朗读内容（不缓存）。
    case emptyContent(String)
    /// `speak` 后 8 秒未收到 `didStart`（最多自动重试一次）。
    case synthesisTimeout(String)

    var title: String {
        switch self {
        case .noVoice:
            return "没有可用的中文语音"
        case .audioSession:
            return "无法启用音频播放"
        case .chapterLoad:
            return "章节加载失败"
        case .emptyContent:
            return "章节没有可朗读的内容"
        case .synthesisTimeout:
            return "语音合成没有响应"
        }
    }

    var message: String {
        switch self {
        case .noVoice:
            return "系统没有安装中文语音。请到 设置 → 辅助功能 → 朗读内容 → 声音 → 中文 下载音色后重试。"
        case let .audioSession(message):
            return message
        case let .chapterLoad(_, chapterTitle, message):
            let prefix = chapterTitle.isEmpty ? "" : "「\(chapterTitle)」："
            return prefix + message
        case let .emptyContent(message):
            return message
        case let .synthesisTimeout(message):
            return message
        }
    }

    /// 章节加载失败的目标章 ID（仅 `.chapterLoad`）。
    var failedChapterID: String? {
        if case let .chapterLoad(chapterID, _, _) = self {
            return chapterID
        }
        return nil
    }
}

/// 播放状态机（设计方案 4.4）。
enum PlaybackState: Equatable {
    case idle
    case loading
    case playing
    case paused(PauseReason)
    case finishedBook
    case failed(TTSFailure)
}

/// 系统 TTS 听书控制器（M4 / 设计方案 4.2–4.10）。
///
/// 职责：
/// - 唯一持有 `AVSpeechSynthesizer`；一次只提交一个 utterance；用代际令牌（`generation`）忽略过期回调；
/// - `stopSpeaking(.immediate)` 后不立即 `speak`：待读段记为 `pendingUtterance`，在 `didCancel` 或下一轮主队列提交；
/// - 章节正文统一经 `ChapterContentService`（缓存优先、自动下一章按需加载、接近章末预取）；
/// - 位置统一经 `ProgressRepository.updateLocator(mode: .listen)` 写入（约 2 秒尾随节流 + 关键时刻立即落盘）；
/// - 协调 `AudioSessionCoordinator` / `NowPlayingCoordinator` / `RemoteCommandCoordinator` / `SleepTimer` / `VoiceCatalog`。
@MainActor
final class TTSController: NSObject, ObservableObject {

    // MARK: - 对 UI 发布的状态

    @Published private(set) var state: PlaybackState = .idle
    @Published private(set) var book: Book?
    @Published private(set) var currentChapterID: String?
    @Published private(set) var currentChapterTitle: String = ""
    @Published private(set) var currentLocator: ReadingLocator?
    @Published private(set) var currentSegment: SpeechSegment?
    @Published private(set) var segmentIndex: Int = 0
    @Published private(set) var segmentCount: Int = 0
    /// 章内估算进度 0…1（仅展示）。
    @Published private(set) var progress: Double = 0
    /// 估算已播 / 总时长（秒，仅展示）。
    @Published private(set) var estimatedElapsed: Double = 0
    @Published private(set) var estimatedDuration: Double = 0
    /// 用户倍速 0.5…2.0。
    @Published private(set) var rate: Double = SpeechRateMapper.defaultMultiplier
    @Published private(set) var voiceID: String?
    @Published private(set) var voiceName: String = ""
    @Published private(set) var voiceOptions: [VoiceOption] = []
    @Published private(set) var autoNext: Bool = true
    /// 最近一次选择 / 正在计时的定时档位（分钟）。
    @Published private(set) var sleepTimerMinutes: Int?
    /// 定时剩余秒数（未计时为 nil）。
    @Published private(set) var sleepTimerRemaining: Int?
    /// true 表示这是启动后恢复的“会话占位”（暂停态迷你播放器，尚未加载正文），点播放后才真正开始。
    @Published private(set) var isDormant: Bool = false
    /// 一次性提示（中断、音色回退、定时结束等），由 UI 展示后可清除。
    @Published var notice: String?

    // MARK: - 依赖

    private let contentService: ChapterContentService?
    private let booksRepo: BookRepository?
    private let chaptersRepo: ChapterRepository?
    private let progressRepo: ProgressRepository?
    private let cacheService: CacheService?
    private let coverStore: CoverStore?
    private let defaults: UserDefaults?

    private let audioSession: AudioSessionCoordinator
    private let nowPlaying: NowPlayingCoordinator
    private let remote: RemoteCommandCoordinator
    private let sleepTimer: SleepTimer

    private let synthesizerOwner: SynthesizerOwner

    // MARK: - 会话与队列

    private var sessionChapters: [Chapter] = []
    private var segments: [SpeechSegment] = []
    private var cursor: SpeechQueueCursor?
    private var generation = 0
    private var currentUtterance: AVSpeechUtterance?
    private var pendingUtterance: AVSpeechUtterance?
    private var pendingGeneration = 0
    private var configured = false

    // MARK: - 进度与节流

    /// 当前段内已读到的 UTF-16 偏移（来自 `willSpeakRange`）。
    private var speakRangeOffset = 0
    private var lastUIPublishAt: TimeInterval = 0
    private var lastNowPlayingAt: TimeInterval = 0
    private var segmentStartedAt: TimeInterval = 0
    private var estimator = SpeechRateEstimator()
    private var trailingFlushTask: Task<Void, Never>?
    private var pendingFlushLocator: ReadingLocator?

    // MARK: - 看门狗、失败上下文、中断

    private var watchdogTask: Task<Void, Never>?
    private var timeoutRetryCount = 0
    private var pendingAutoNextChapterID: String?
    private var wasPlayingBeforeInterruption = false

    // MARK: - 预取、后台任务、异步加载

    private var prefetchTask: Task<Void, Never>?
    private var prefetchedChapterID: String?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    // MARK: - 默认设置（新书继承）

    private var defaultRate: Double = SpeechRateMapper.defaultMultiplier
    private var defaultVoiceID: String?
    private var defaultAutoNext: Bool = true
    private var defaultTimerMinutes: Int?

    private enum Keys {
        static let rate = "tts.rate"
        static let voiceID = "tts.voiceID"
        static let autoNext = "tts.autoNext"
        static let timerMinutes = "tts.timerMinutes"
        static let cacheLimitBytes = "cache.limitBytes"
    }

    // MARK: - 初始化

    init(
        contentService: ChapterContentService?,
        books: BookRepository?,
        chapters: ChapterRepository?,
        progress: ProgressRepository?,
        cacheService: CacheService?,
        coverStore: CoverStore?,
        defaults: UserDefaults = .standard
    ) {
        self.contentService = contentService
        self.booksRepo = books
        self.chaptersRepo = chapters
        self.progressRepo = progress
        self.cacheService = cacheService
        self.coverStore = coverStore
        self.defaults = defaults
        self.audioSession = AudioSessionCoordinator()
        self.nowPlaying = NowPlayingCoordinator()
        self.remote = RemoteCommandCoordinator()
        self.sleepTimer = SleepTimer()
        self.synthesizerOwner = SynthesizerOwner()
        super.init()
        self.synthesizerOwner.synthesizer.delegate = self
        loadDefaults()
        configureIfNeeded()
    }

    /// 听书所需服务是否装配完成（数据库打开失败时为 false）。
    var isAvailable: Bool {
        contentService != nil && booksRepo != nil && chaptersRepo != nil && progressRepo != nil
    }

    // MARK: - 派生状态（UI 用）

    var isPlaying: Bool { state == .playing }
    var isLoading: Bool { state == .loading }
    /// 正在发声或正在加载（此时 TTS 是位置的唯一写者，阅读器不得写位置）。
    var isActivelySpeaking: Bool { state == .playing || state == .loading }
    var hasActiveSession: Bool { book != nil && state != .idle }
    var failure: TTSFailure? {
        if case let .failed(failure) = state { return failure }
        return nil
    }

    /// 当前生效的音色 id（`voiceID == nil` 时为首个中文音色）。
    var effectiveVoiceID: String? {
        if let voiceID { return voiceID }
        return voiceOptions.first?.id
    }

    /// 是否有上一章（第一章 / 无会话时为 false）。
    var canGoPrevious: Bool {
        guard state != .idle, let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }) else { return false }
        return idx > 0
    }

    /// 是否有下一章（最后一章 / 无会话时为 false）。
    var canGoNext: Bool {
        guard state != .idle, let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }) else { return false }
        return idx + 1 < sessionChapters.count
    }

    var statusText: String {
        if isDormant, case .paused = state {
            return "已暂停 · 点播放续听"
        }
        switch state {
        case .idle:
            return "未在播放"
        case .loading:
            return "正在准备章节…"
        case .playing:
            return "正在朗读"
        case let .paused(reason):
            switch reason {
            case .user:
                return "已暂停"
            case .timerFired:
                return "定时已停止"
            case .interruption:
                return "已中断，点继续可恢复"
            case .routeChanged:
                return "音频设备已断开，已暂停"
            case .mediaServicesReset:
                return "音频服务已重置，点继续重试"
            }
        case .finishedBook:
            return "已听完本书"
        case let .failed(failure):
            return failure.title
        }
    }

    /// 主按钮（播放 / 暂停 / 重试）的语义动作。
    func primaryAction() {
        switch state {
        case .playing, .loading:
            pause(reason: .user)
        case .paused, .finishedBook, .failed:
            resume()
        case .idle:
            break
        }
    }

    func clearNotice() {
        notice = nil
    }

    // MARK: - 默认设置与每书设置

    private func loadDefaults() {
        if let stored = defaults?.object(forKey: Keys.rate) as? Double, stored.isFinite {
            defaultRate = SpeechRateMapper.snapMultiplier(stored)
        } else {
            defaultRate = SpeechRateMapper.defaultMultiplier
        }
        if let storedVoice = defaults?.string(forKey: Keys.voiceID), !storedVoice.isEmpty {
            defaultVoiceID = storedVoice
        } else {
            defaultVoiceID = nil
        }
        if let storedAuto = defaults?.object(forKey: Keys.autoNext) as? Bool {
            defaultAutoNext = storedAuto
        } else {
            defaultAutoNext = true
        }
        if let storedTimer = defaults?.object(forKey: Keys.timerMinutes) as? Int, [15, 30, 60].contains(storedTimer) {
            defaultTimerMinutes = storedTimer
        } else {
            defaultTimerMinutes = nil
        }
        rate = defaultRate
        voiceID = defaultVoiceID
        autoNext = defaultAutoNext
        sleepTimerMinutes = defaultTimerMinutes
    }

    private func persistDefaults() {
        defaults?.set(rate, forKey: Keys.rate)
        if let voiceID {
            defaults?.set(voiceID, forKey: Keys.voiceID)
        } else {
            defaults?.removeObject(forKey: Keys.voiceID)
        }
        defaults?.set(autoNext, forKey: Keys.autoNext)
        if let sleepTimerMinutes {
            defaults?.set(sleepTimerMinutes, forKey: Keys.timerMinutes)
        } else {
            defaults?.removeObject(forKey: Keys.timerMinutes)
        }
    }

    /// 新会话：优先本书保存的听书设置，否则继承全局默认。
    private func applyBookSettings(bookID: String) {
        let saved = try? progressRepo?.fetchListeningProgress(bookID: bookID)
        rate = SpeechRateMapper.snapMultiplier(saved?.rate ?? defaultRate)
        voiceID = saved?.voiceID ?? defaultVoiceID
        autoNext = saved?.autoNext ?? defaultAutoNext
        sleepTimerMinutes = saved?.timerMinutes ?? defaultTimerMinutes
    }

    private func currentSettings() -> ProgressRepository.ListeningSettings {
        ProgressRepository.ListeningSettings(
            rate: rate,
            voiceID: voiceID,
            autoNext: autoNext,
            timerMinutes: sleepTimerMinutes
        )
    }

    // MARK: - 协调器接线

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true

        audioSession.startObserving()
        audioSession.onInterruption = { [weak self] event in self?.handleInterruption(event) }
        audioSession.onRouteChange = { [weak self] event in self?.handleRouteChange(event) }
        audioSession.onMediaServicesReset = { [weak self] in self?.handleMediaServicesReset() }

        sleepTimer.onFire = { [weak self] in self?.handleTimerFired() }
        sleepTimer.onTick = { [weak self] remaining in self?.sleepTimerRemaining = remaining }

        remote.onPlay = { [weak self] in self?.handleRemotePlay() }
        remote.onPause = { [weak self] in self?.handleRemotePause() }
        remote.onToggle = { [weak self] in self?.handleRemoteToggle() }
        remote.onNext = { [weak self] in self?.nextChapter() }
        remote.onPrevious = { [weak self] in self?.previousChapter() }
        remote.registerOnce()
    }

    // MARK: - 音色

    private var simulateNoVoice: Bool {
        defaults?.bool(forKey: VoiceCatalog.simulateNoVoiceKey) ?? false
    }

    /// 重新读取系统中文音色列表并刷新当前音色名（App 启动、进入音色页、开始播放时调用）。
    func refreshVoiceOptions() {
        let voices = VoiceCatalog.systemVoices(simulateNoVoice: simulateNoVoice)
        voiceOptions = VoiceCatalog.options(from: voices)
        if let resolved = VoiceCatalog.resolve(savedVoiceID: voiceID, voices: voices) {
            voiceName = resolved.displayName
        } else {
            voiceName = ""
        }
    }

    private func resolveVoiceForPlayback() -> (resolved: ResolvedVoice, voices: [AVSpeechSynthesisVoice])? {
        let voices = VoiceCatalog.systemVoices(simulateNoVoice: simulateNoVoice)
        guard let resolved = VoiceCatalog.resolve(savedVoiceID: voiceID, voices: voices) else { return nil }
        return (resolved, voices)
    }

    // MARK: - 启动后恢复（不自动播放）

    /// 查找最近有听书记录的书，恢复为暂停态迷你播放器（不自动播放，位置取统一位置）。
    /// 若上次是阅读（`lastPlayedAt == nil` 且 `last_mode == .read`）则跳过。
    func restoreDormantSession() {
        guard state == .idle, book == nil else { return }
        guard let booksRepo, let chaptersRepo, let progressRepo else { return }
        guard let all = try? booksRepo.fetchAll() else { return }

        for candidate in all {
            guard let listening = try? progressRepo.fetchListeningProgress(bookID: candidate.id) else { continue }
            let reading = try? progressRepo.fetchReadingProgress(bookID: candidate.id)
            guard listening.lastPlayedAt != nil || reading?.lastMode == .listen else { continue }
            guard let list = try? chaptersRepo.fetch(bookID: candidate.id), !list.isEmpty else { continue }
            let locator = reading?.locator ?? listening.locator
            guard let idx = list.firstIndex(where: { $0.id == locator.chapterID }) else { continue }

            book = candidate
            sessionChapters = list
            currentChapterID = list[idx].id
            currentChapterTitle = list[idx].title
            currentLocator = locator
            currentSegment = nil
            segments = []
            cursor = nil
            segmentCount = 0
            segmentIndex = 0
            progress = 0
            estimatedElapsed = 0
            estimatedDuration = 0
            rate = SpeechRateMapper.snapMultiplier(listening.rate)
            voiceID = listening.voiceID
            autoNext = listening.autoNext
            sleepTimerMinutes = listening.timerMinutes
            sleepTimerRemaining = nil
            isDormant = true
            state = .paused(.user)
            refreshVoiceOptions()
            updateRemoteCommands()
            return
        }
    }

    // MARK: - 三个入口

    /// 阅读器“听当前”：从指定章节的指定段落开头开始朗读。
    func listenFromReader(bookID: String, chapterID: String, paragraphIndex: Int) async {
        await startSession(bookID: bookID, chapterID: chapterID, startParagraph: max(0, paragraphIndex), startOffset: 0, autoplay: true)
    }

    /// 目录“听”：从本章章首开始朗读。
    func listenFromChapterStart(bookID: String, chapterID: String) async {
        await startSession(bookID: bookID, chapterID: chapterID, startParagraph: 0, startOffset: 0, autoplay: true)
    }

    /// 书架续听 / 休眠会话点播放：从统一位置所在段开头开始。
    func listenFromSavedPosition(bookID: String) async {
        guard let chaptersRepo, let progressRepo else { return }
        guard let list = try? chaptersRepo.fetch(bookID: bookID), let first = list.first else {
            state = .failed(.chapterLoad(chapterID: "", chapterTitle: "", message: "这本书没有可朗读的章节（目录为空）。"))
            return
        }
        let reading = try? progressRepo.fetchReadingProgress(bookID: bookID)
        if let reading, list.contains(where: { $0.id == reading.chapterID }) {
            await startSession(
                bookID: bookID,
                chapterID: reading.chapterID,
                startParagraph: max(0, reading.paragraphIndex),
                startOffset: max(0, reading.charOffset),
                autoplay: true
            )
        } else {
            await startSession(bookID: bookID, chapterID: first.id, startParagraph: 0, startOffset: 0, autoplay: true)
        }
    }

    // MARK: - 新会话

    private func startSession(bookID: String, chapterID: String, startParagraph: Int, startOffset: Int, autoplay: Bool) async {
        configureIfNeeded()
        guard let booksRepo, let chaptersRepo else {
            state = .failed(.chapterLoad(chapterID: chapterID, chapterTitle: "", message: "本地数据不可用，无法开始听书。"))
            return
        }
        guard let targetBook = try? booksRepo.fetch(id: bookID) else {
            state = .failed(.chapterLoad(chapterID: chapterID, chapterTitle: "", message: "未找到这本书（可能已从书架删除）。"))
            return
        }
        guard let list = try? chaptersRepo.fetch(bookID: bookID), !list.isEmpty else {
            state = .failed(.chapterLoad(chapterID: chapterID, chapterTitle: "", message: "这本书没有可朗读的章节（目录为空）。"))
            return
        }
        guard let targetIndex = list.firstIndex(where: { $0.id == chapterID }) else {
            state = .failed(.emptyContent("章节不存在（可能目录已刷新），请重新选择章节。"))
            return
        }

        // 结束旧会话（不落盘旧位置，避免把旧书/旧章节写成当前进度）
        teardownSession(flushCurrent: false)
        applyBookSettings(bookID: bookID)

        book = targetBook
        sessionChapters = list
        currentChapterID = chapterID
        currentChapterTitle = list[targetIndex].title
        currentSegment = nil
        segments = []
        cursor = nil
        segmentCount = 0
        segmentIndex = 0
        progress = 0
        estimatedElapsed = 0
        estimatedDuration = 0
        isDormant = false
        pendingAutoNextChapterID = nil
        prefetchedChapterID = nil
        timeoutRetryCount = 0
        sleepTimer.cancel()
        sleepTimerRemaining = nil
        estimator.reset()
        refreshVoiceOptions()

        // 激活音频会话
        do {
            try audioSession.activate()
        } catch {
            state = .failed(.audioSession("无法启用音频播放，可能被其他应用占用。"))
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            return
        }

        // 无中文音色：开始前即失败，不退回英文朗读
        if resolveVoiceForPlayback() == nil {
            state = .failed(.noVoice)
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            return
        }

        let locator = ReadingLocator(
            chapterID: chapterID,
            chapterIndex: list[targetIndex].index,
            paragraphIndex: max(startParagraph, 0),
            utf16Offset: max(startOffset, 0)
        )
        currentLocator = locator
        flushLocator(locator)

        generation += 1
        let gen = generation
        await loadAndStart(chapterID: chapterID, startLocator: locator, autoplay: autoplay, afterAutoNext: false, generation: gen)
    }

    /// 停止发声 / 取消在途任务 / 清理与当前会话绑定的临时状态（不重置 UI 展示字段）。
    private func teardownSession(flushCurrent: Bool) {
        if flushCurrent {
            flushCurrentPositionNow()
        }
        generation += 1
        cancelWatchdog()
        cancelTrailingFlush()
        prefetchTask?.cancel()
        prefetchTask = nil
        pendingUtterance = nil
        currentUtterance = nil
        if synthesizerOwner.synthesizer.isSpeaking || synthesizerOwner.synthesizer.isPaused {
            _ = synthesizerOwner.synthesizer.stopSpeaking(at: .immediate)
        }
        endBackgroundTask()
        sleepTimer.cancel()
        wasPlayingBeforeInterruption = false
    }

    // MARK: - 加载章节并开始朗读

    private func loadAndStart(chapterID: String, startLocator: ReadingLocator, autoplay: Bool, afterAutoNext: Bool, generation gen: Int) async {
        guard let contentService, let currentBook = book else {
            fail(.chapterLoad(chapterID: chapterID, chapterTitle: "", message: "听书服务不可用，无法加载章节。"), pendingAutoNext: afterAutoNext ? chapterID : nil)
            return
        }
        state = .loading
        timeoutRetryCount = 0
        let fallbackTitle = sessionChapters.first(where: { $0.id == chapterID })?.title ?? ""
        beginBackgroundTaskIfNeeded()

        do {
            let loaded = try await contentService.loadChapter(
                bookID: currentBook.id,
                chapterID: chapterID,
                allowNetwork: true,
                now: Date().timeIntervalSince1970
            )
            guard gen == generation else { return }
            endBackgroundTask()

            let built: [SpeechSegment]
            do {
                built = try SpeechQueueBuilder.build(paragraphs: loaded.paragraphs)
            } catch {
                // 空章节：不缓存、不进入队列；位置保持在上一次成功落盘处
                fail(
                    .emptyContent("章节「\(loaded.chapter.title)」没有可朗读的正文。可尝试刷新目录或更换章节。"),
                    pendingAutoNext: afterAutoNext ? chapterID : nil
                )
                return
            }

            if let idx = sessionChapters.firstIndex(where: { $0.id == chapterID }) {
                sessionChapters[idx] = loaded.chapter
            }
            segments = built
            cursor = SpeechQueueCursor(segments: built)
            currentSegment = nil
            segmentCount = built.count
            segmentIndex = 0
            currentChapterID = chapterID
            currentChapterTitle = loaded.chapter.title
            pendingAutoNextChapterID = nil
            prefetchedChapterID = nil
            estimator.reset()
            pendingFlushLocator = nil
            timeoutRetryCount = 0

            let target = ReadingLocator(
                chapterID: chapterID,
                chapterIndex: loaded.chapter.index,
                paragraphIndex: max(startLocator.paragraphIndex, 0),
                utf16Offset: max(startLocator.utf16Offset, 0)
            )
            let startIndex = SpeechLocatorResolver.segmentIndex(for: target, in: built) ?? 0
            cursor?.jump(to: startIndex)
            segmentIndex = startIndex

            if let first = cursor?.current {
                updatePublishedSegment(first, offsetInSegment: 0)
                flushLocator(locatorForSegment(first, offsetInSegment: 0))
            } else {
                fail(.emptyContent("章节「\(loaded.chapter.title)」没有可朗读的正文。"), pendingAutoNext: afterAutoNext ? chapterID : nil)
                return
            }

            enforceCacheLimit(protectedBookID: currentBook.id)
            updateRemoteCommands()

            if autoplay {
                beginSpeakingCurrentSegment()
            } else {
                state = .paused(.user)
                isDormant = false
                updateNowPlaying(isPlaying: false, force: true)
                updateRemoteCommands()
            }
        } catch {
            guard gen == generation else { return }
            endBackgroundTask()
            if Self.isCancellation(error) { return }
            let message = SourceDisplay.errorText(error)
            fail(.chapterLoad(chapterID: chapterID, chapterTitle: fallbackTitle, message: message), pendingAutoNext: afterAutoNext ? chapterID : nil)
        }
    }

    // MARK: - 朗读提交

    private var synthesizer: AVSpeechSynthesizer { synthesizerOwner.synthesizer }

    /// 提交当前段：先作废旧 utterance，再把新 utterance 记为 pending，等 didCancel 或下一轮主队列提交。
    private func beginSpeakingCurrentSegment() {
        guard let segment = cursor?.current else {
            if segments.isEmpty {
                fail(.emptyContent("章节没有可朗读的内容。"))
            } else {
                handleChapterFinished()
            }
            return
        }
        guard let resolvedPair = resolveVoiceForPlayback() else {
            fail(.noVoice)
            return
        }
        applyResolvedVoice(resolvedPair.resolved, voices: resolvedPair.voices)
        do {
            try audioSession.activate()
        } catch {
            fail(.audioSession("无法启用音频播放，可能被其他应用占用。"))
            return
        }

        generation += 1
        let gen = generation
        cancelWatchdog()
        pendingUtterance = nil

        let utterance = AVSpeechUtterance(string: segment.text)
        utterance.voice = resolvedPair.resolved.voice
        utterance.rate = SpeechRateMapper.utteranceRate(for: rate)
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = 0
        utterance.postUtteranceDelay = 0

        // 旧 utterance 作废：之后到达的 didFinish / willSpeakRange 因不匹配而被忽略
        currentUtterance = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            _ = synthesizer.stopSpeaking(at: .immediate)
        }
        pendingUtterance = utterance
        pendingGeneration = gen
        // 不立刻 speak：等 didCancel 或下一轮主队列提交，避免旧取消与新朗读互相吞掉
        Task { @MainActor [weak self] in
            self?.submitPendingIfPossible()
        }
    }

    private func submitPendingIfPossible() {
        guard let utterance = pendingUtterance, pendingGeneration == generation else { return }
        guard !synthesizer.isSpeaking, !synthesizer.isPaused else { return }
        pendingUtterance = nil
        currentUtterance = utterance
        speakRangeOffset = 0
        segmentStartedAt = 0
        lastUIPublishAt = 0
        state = .loading
        synthesizer.speak(utterance)
        startWatchdog(generation: pendingGeneration, segmentID: cursor?.current?.id ?? -1)
    }

    private func applyResolvedVoice(_ resolved: ResolvedVoice, voices: [AVSpeechSynthesisVoice]) {
        voiceOptions = VoiceCatalog.options(from: voices)
        let hadSavedVoice = voiceID != nil
        let changed = voiceID != resolved.identifier
        voiceName = resolved.displayName
        if changed || resolved.didFallBack {
            voiceID = resolved.identifier
            persistDefaults()
            writeSettingsOnly()
        }
        if resolved.didFallBack, hadSavedVoice {
            notice = "原音色已不可用，已切换为系统默认中文音色「\(resolved.displayName)」。"
        }
    }

    // MARK: - 看门狗（8 秒 didStart 超时）

    private func startWatchdog(generation gen: Int, segmentID: Int) {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.handleSynthesisTimeout(generation: gen, segmentID: segmentID)
        }
    }

    private func cancelWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func handleSynthesisTimeout(generation gen: Int, segmentID: Int) {
        guard gen == generation, let current = cursor?.current, current.id == segmentID else { return }
        guard state == .playing || state == .loading else { return }
        if timeoutRetryCount == 0 {
            // 自动重试一次：重新提交当前段
            timeoutRetryCount = 1
            beginSpeakingCurrentSegment()
            return
        }
        fail(.synthesisTimeout("系统语音 8 秒内没有开始朗读，已停止。可点重试或更换音色。"))
    }

    // MARK: - Delegate 处理（主 Actor）

    private func handleDidStart(_ utterance: AVSpeechUtterance) {
        guard utterance === currentUtterance, let segment = cursor?.current else { return }
        cancelWatchdog()
        timeoutRetryCount = 0
        segmentStartedAt = Date().timeIntervalSince1970
        lastUIPublishAt = 0
        state = .playing
        isDormant = false
        updatePublishedSegment(segment, offsetInSegment: 0)
        flushLocator(locatorForSegment(segment, offsetInSegment: 0))
        updateNowPlaying(isPlaying: true, force: true)
        updateRemoteCommands()
        checkPrefetch(for: segment)
    }

    private func handleWillSpeakRange(_ utterance: AVSpeechUtterance, range: NSRange) {
        guard utterance === currentUtterance, state == .playing, let segment = cursor?.current else { return }
        let offset = min(max(range.location, 0), segment.utf16Length)
        speakRangeOffset = offset
        let now = Date().timeIntervalSince1970
        guard now - lastUIPublishAt >= 0.25 else { return }
        lastUIPublishAt = now
        updatePublishedSegment(segment, offsetInSegment: offset)
        scheduleTrailingFlush(locatorForSegment(segment, offsetInSegment: offset))
        updateNowPlaying(isPlaying: true, force: false)
    }

    private func handleDidFinish(_ utterance: AVSpeechUtterance) {
        guard utterance === currentUtterance, state == .playing, let segment = cursor?.current else { return }
        cancelWatchdog()
        let now = Date().timeIntervalSince1970
        if segmentStartedAt > 0 {
            estimator.record(utf16Length: segment.utf16Length, duration: max(now - segmentStartedAt, 0.05), multiplier: rate)
        }
        currentUtterance = nil
        segmentStartedAt = 0
        advanceAfterSegmentFinished()
    }

    private func handleDidCancel(_ utterance: AVSpeechUtterance) {
        if utterance === currentUtterance {
            currentUtterance = nil
        }
        submitPendingIfPossible()
    }

    // MARK: - 队列推进

    private func advanceAfterSegmentFinished() {
        guard var currentCursor = cursor else { return }
        let next = currentCursor.advance()
        cursor = currentCursor
        if let next {
            segmentIndex = currentCursor.currentIndex
            updatePublishedSegment(next, offsetInSegment: 0)
            flushLocator(locatorForSegment(next, offsetInSegment: 0))
            updateNowPlaying(isPlaying: true, force: true)
            beginSpeakingCurrentSegment()
        } else {
            handleChapterFinished()
        }
    }

    /// 本章队列读完：自动下一章 / 停在章末 / 全书听完。
    private func handleChapterFinished() {
        guard let last = segments.last, book != nil else { return }
        let endLocator = locatorForSegment(last, offsetInSegment: last.utf16Length)
        currentLocator = endLocator
        currentSegment = last
        progress = 1.0
        estimatedElapsed = estimatedDuration

        let nextChapter: Chapter? = {
            guard let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }), idx + 1 < sessionChapters.count else {
                return nil
            }
            return sessionChapters[idx + 1]
        }()

        if let nextChapter, autoNext {
            // 先 flush 当前章末尾；目标章加载成功后才把位置切到新章开头
            flushLocator(endLocator)
            state = .loading
            pendingAutoNextChapterID = nextChapter.id
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            generation += 1
            let gen = generation
            let target = ReadingLocator(chapterID: nextChapter.id, chapterIndex: nextChapter.index, paragraphIndex: 0, utf16Offset: 0)
            Task { [weak self] in
                await self?.loadAndStart(chapterID: nextChapter.id, startLocator: target, autoplay: true, afterAutoNext: true, generation: gen)
            }
        } else if nextChapter != nil {
            // 自动下一章已关闭：停在章末暂停
            sleepTimer.cancel()
            sleepTimerRemaining = nil
            flushLocator(endLocator)
            state = .paused(.user)
            isDormant = false
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            notice = "本章已读完（自动下一章已关闭），可在播放器中手动切到下一章。"
        } else {
            // 最后一章读完：全书听完，进度 100%
            sleepTimer.cancel()
            sleepTimerRemaining = nil
            flushLocator(endLocator)
            state = .finishedBook
            isDormant = false
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            notice = "已听完本书。"
            NotificationCenter.default.post(name: .novelReaderLibraryChanged, object: nil)
        }
    }

    // MARK: - 暂停 / 恢复 / 停止

    /// 暂停（默认用户暂停）。`.playing` 时暂停发声并落盘当前段内偏移；`.loading` 时取消加载结果。
    func pause(reason: PauseReason = .user) {
        guard book != nil else { return }
        switch state {
        case .playing:
            pauseForReason(reason)
        case .loading:
            generation += 1
            endBackgroundTask()
            cancelWatchdog()
            pendingUtterance = nil
            state = .paused(reason)
            isDormant = false
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            switch reason {
            case .timerFired:
                notice = "定时已到，已暂停播放。"
            case .user:
                break
            case .interruption:
                notice = "播放已中断，点继续可恢复。"
            case .routeChanged:
                notice = "音频设备已断开，已暂停播放。"
            case .mediaServicesReset:
                notice = "音频服务已重置，请点继续重试。"
            }
        default:
            break
        }
    }

    /// 阅读器手动切章 / 目录跳转 / 点“听当前”前调用：暂停并落盘（不改变听书队列，下次 resume 以统一位置为准）。
    func pauseForNavigation() async {
        guard state == .playing || state == .loading else { return }
        pause(reason: .user)
    }

    private func pauseForReason(_ reason: PauseReason) {
        guard state == .playing else { return }
        wasPlayingBeforeInterruption = reason == .interruption
        cancelWatchdog()
        pendingUtterance = nil

        if let segment = cursor?.current {
            let locator = locatorForSegment(segment, offsetInSegment: speakRangeOffset)
            currentLocator = locator
            if synthesizer.isSpeaking, !synthesizer.isPaused {
                _ = synthesizer.pauseSpeaking(at: .immediate)
            }
            // 立即落盘当前字符位置，并取消尚未执行的尾随写
            flushLocator(locator)
        }

        state = .paused(reason)
        isDormant = false
        updateNowPlaying(isPlaying: false, force: true)
        updateRemoteCommands()
        switch reason {
        case .user:
            break
        case .timerFired:
            notice = "定时已到，已暂停播放。"
        case .interruption:
            notice = "播放已中断，点继续可恢复。"
        case .routeChanged:
            notice = "音频设备已断开，已暂停播放。"
        case .mediaServicesReset:
            notice = "音频服务已重置，点继续重试。"
        }
    }

    /// 恢复播放：暂停中同段优先 `continueSpeaking()`；否则以统一位置（`ReadingProgress`）所在段开头重建。
    func resume() {
        switch state {
        case .paused, .finishedBook, .failed:
            break
        case .idle, .loading, .playing:
            return
        }
        guard let currentBook = book else { return }
        configureIfNeeded()

        // 章节加载失败：交给 retry 按失败上下文重试（自动下一章失败时记住目标章）
        if case let .failed(failure) = state, failure.failedChapterID != nil {
            retry()
            return
        }
        // 定时已触发过：清除计时后允许继续
        if case .paused(.timerFired) = state {
            sleepTimer.cancel()
            sleepTimerRemaining = nil
            sleepTimerMinutes = nil
            persistDefaults()
        }
        // 暂停期间目录可能已刷新：刷新章节快照并按新的章节索引校正
        refreshChapterSnapshot()
        if voiceOptions.isEmpty || voiceName.isEmpty {
            refreshVoiceOptions()
        }
        do {
            try audioSession.activate()
        } catch {
            state = .failed(.audioSession("无法启用音频播放，可能被其他应用占用。"))
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            return
        }

        let saved = try? progressRepo?.fetchReadingProgress(bookID: currentBook.id)
        let savedLocator = saved?.locator

        if state == .finishedBook {
            // 已听完：从本章开头重新开始
            let start = ReadingLocator(chapterID: currentChapterID ?? "", chapterIndex: sessionChapters.first(where: { $0.id == currentChapterID })?.index ?? 0, paragraphIndex: 0, utf16Offset: 0)
            rebuildFromLocator(start, autoplay: true)
            return
        }
        if isDormant || !isCurrentSegment(savedLocator) {
            // 读到哪里，从哪里听：以 ReadingProgress 当前值为准，从所在段开头播放
            rebuildFromLocator(savedLocator ?? currentLocator, autoplay: true)
            return
        }
        if case .failed = state {
            rebuildFromCurrentSegment()
            return
        }
        // 同一段：优先继续
        if currentUtterance != nil, synthesizer.isPaused, synthesizer.continueSpeaking() {
            state = .playing
            isDormant = false
            segmentStartedAt = Date().timeIntervalSince1970
            timeoutRetryCount = 0
            if let segment = cursor?.current {
                updatePublishedSegment(segment, offsetInSegment: speakRangeOffset)
            }
            updateNowPlaying(isPlaying: true, force: true)
            updateRemoteCommands()
            return
        }
        // 会话失效 / 系统已使当前 utterance 失效：从当前定位所在段开头重建
        rebuildFromCurrentSegment()
    }

    /// 重试失败的操作（按失败上下文）。
    func retry() {
        guard let currentBook = book else { return }
        guard case let .failed(failure) = state else { return }
        configureIfNeeded()
        if let repo = chaptersRepo, let list = try? repo.fetch(bookID: currentBook.id), !list.isEmpty {
            sessionChapters = list
        }
        switch failure {
        case let .chapterLoad(chapterID, _, _):
            let targetID = chapterID.isEmpty ? (pendingAutoNextChapterID ?? currentChapterID ?? "") : chapterID
            reloadAndPlay(chapterID: targetID, afterAutoNext: pendingAutoNextChapterID != nil)
        case .emptyContent:
            if let targetID = pendingAutoNextChapterID {
                reloadAndPlay(chapterID: targetID, afterAutoNext: true)
            } else {
                rebuildFromLocator(currentLocator, autoplay: true)
            }
        case .noVoice, .audioSession, .synthesisTimeout:
            timeoutRetryCount = 0
            rebuildFromLocator(currentLocator, autoplay: true)
        }
    }

    /// 完全停止：落盘当前位置、停用音频会话、清空锁屏信息与全部会话状态。
    func stop() {
        guard book != nil || state != .idle else { return }
        teardownSession(flushCurrent: true)
        audioSession.deactivate()
        nowPlaying.clear()
        remote.setEnabled(false, canNext: false, canPrevious: false)

        state = .idle
        book = nil
        currentChapterID = nil
        currentChapterTitle = ""
        currentLocator = nil
        currentSegment = nil
        segments = []
        cursor = nil
        segmentCount = 0
        segmentIndex = 0
        progress = 0
        estimatedElapsed = 0
        estimatedDuration = 0
        sleepTimerRemaining = nil
        sleepTimerMinutes = nil
        isDormant = false
        pendingAutoNextChapterID = nil
        prefetchedChapterID = nil
        timeoutRetryCount = 0
        estimator.reset()
        persistDefaults()
        NotificationCenter.default.post(name: .novelReaderLibraryChanged, object: nil)
    }

    // MARK: - 切章（上一章 / 下一章）

    func nextChapter() {
        guard book != nil, state != .idle else { return }
        guard let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }) else { return }
        guard idx + 1 < sessionChapters.count else {
            notice = "已经是最后一章。"
            return
        }
        switchChapter(to: idx + 1)
    }

    func previousChapter() {
        guard book != nil, state != .idle else { return }
        guard let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }) else { return }
        guard idx > 0 else {
            notice = "已经是第一章。"
            return
        }
        switchChapter(to: idx - 1)
    }

    private func switchChapter(to index: Int) {
        guard book != nil, state != .idle, index >= 0, index < sessionChapters.count else { return }
        let target = sessionChapters[index]
        let shouldPlay: Bool
        switch state {
        case .playing, .loading:
            shouldPlay = true
        default:
            shouldPlay = false
        }
        let start = ReadingLocator(chapterID: target.id, chapterIndex: target.index, paragraphIndex: 0, utf16Offset: 0)
        if target.id == currentChapterID {
            // 同一章：从章首重读（或暂停态定位于章首）
            flushCurrentPositionNow()
            stopOutputForReload()
            timeoutRetryCount = 0
            rebuildFromLocator(start, autoplay: shouldPlay)
            return
        }
        // 先 flush 当前章位置，再按目标章开头加载
        flushCurrentPositionNow()
        stopOutputForReload()
        pendingAutoNextChapterID = nil
        timeoutRetryCount = 0
        generation += 1
        let gen = generation
        state = .loading
        updateNowPlaying(isPlaying: false, force: true)
        updateRemoteCommands()
        Task { [weak self] in
            await self?.loadAndStart(chapterID: target.id, startLocator: start, autoplay: shouldPlay, afterAutoNext: false, generation: gen)
        }
    }

    /// 停掉当前发声并作废旧回调（不落盘、不动定时器）。
    private func stopOutputForReload() {
        generation += 1
        cancelWatchdog()
        cancelTrailingFlush()
        pendingUtterance = nil
        if let utterance = currentUtterance {
            currentUtterance = nil
            _ = utterance
        }
        if synthesizer.isSpeaking || synthesizer.isPaused {
            _ = synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - 重建与重载

    /// 从当前定位所在段开头重建 utterance（会话失效、中断恢复、设置变更重读）。
    private func rebuildFromCurrentSegment() {
        guard let segment = cursor?.current else {
            if segments.isEmpty {
                fail(.emptyContent("章节没有可朗读的内容。"))
            } else {
                handleChapterFinished()
            }
            return
        }
        stopOutputForReload()
        timeoutRetryCount = 0
        state = .loading
        updateNowPlaying(isPlaying: false, force: true)
        updatePublishedSegment(segment, offsetInSegment: 0)
        flushLocator(locatorForSegment(segment, offsetInSegment: 0))
        beginSpeakingCurrentSegment()
    }

    /// 从统一位置重新开始：同章直接定位到所在段开头；跨章走 `loadAndStart` 重载目标章。
    private func rebuildFromLocator(_ locator: ReadingLocator?, autoplay: Bool) {
        let target = locator ?? currentLocator
        guard let target else { return }
        let chapterID: String
        if sessionChapters.contains(where: { $0.id == target.chapterID }) {
            chapterID = target.chapterID
        } else if let currentChapterID {
            chapterID = currentChapterID
        } else {
            return
        }
        guard let idx = sessionChapters.firstIndex(where: { $0.id == chapterID }) else { return }

        if chapterID == currentChapterID, !segments.isEmpty {
            // 同一章且已有队列：无需重新加载，直接定位到目标段开头
            stopOutputForReload()
            timeoutRetryCount = 0
            let startIndex = SpeechLocatorResolver.segmentIndex(for: target, in: segments) ?? 0
            cursor?.jump(to: startIndex)
            segmentIndex = startIndex
            if autoplay {
                if let segment = cursor?.current {
                    updatePublishedSegment(segment, offsetInSegment: 0)
                    flushLocator(locatorForSegment(segment, offsetInSegment: 0))
                }
                state = .loading
                beginSpeakingCurrentSegment()
            } else {
                state = .paused(.user)
                isDormant = false
                if let segment = cursor?.current {
                    updatePublishedSegment(segment, offsetInSegment: 0)
                    flushLocator(locatorForSegment(segment, offsetInSegment: 0))
                }
                updateNowPlaying(isPlaying: false, force: true)
                updateRemoteCommands()
            }
            return
        }

        // 跨章 / 队列尚未加载：重新加载目标章
        stopOutputForReload()
        timeoutRetryCount = 0
        pendingAutoNextChapterID = nil
        generation += 1
        let gen = generation
        state = .loading
        updateNowPlaying(isPlaying: false, force: true)
        updateRemoteCommands()
        let chapter = sessionChapters[idx]
        let start = ReadingLocator(
            chapterID: chapter.id,
            chapterIndex: chapter.index,
            paragraphIndex: max(target.paragraphIndex, 0),
            utf16Offset: max(target.utf16Offset, 0)
        )
        Task { [weak self] in
            await self?.loadAndStart(chapterID: chapter.id, startLocator: start, autoplay: autoplay, afterAutoNext: false, generation: gen)
        }
    }

    /// 重载指定章节并从头播放（重试失败章节）。
    private func reloadAndPlay(chapterID: String, afterAutoNext: Bool) {
        guard let idx = sessionChapters.firstIndex(where: { $0.id == chapterID }) else {
            rebuildFromLocator(currentLocator, autoplay: true)
            return
        }
        stopOutputForReload()
        timeoutRetryCount = 0
        generation += 1
        let gen = generation
        state = .loading
        updateNowPlaying(isPlaying: false, force: true)
        updateRemoteCommands()
        let chapter = sessionChapters[idx]
        let start = ReadingLocator(chapterID: chapter.id, chapterIndex: chapter.index, paragraphIndex: 0, utf16Offset: 0)
        Task { [weak self] in
            await self?.loadAndStart(chapterID: chapter.id, startLocator: start, autoplay: true, afterAutoNext: afterAutoNext, generation: gen)
        }
    }

    /// 刷新章节快照（目录刷新后恢复播放前调用）：章节索引 / 标题按最新目录校正。
    private func refreshChapterSnapshot() {
        guard let currentBook = book, let chaptersRepo else { return }
        guard let list = try? chaptersRepo.fetch(bookID: currentBook.id), !list.isEmpty else { return }
        sessionChapters = list
        if let id = currentChapterID, let idx = list.firstIndex(where: { $0.id == id }) {
            sessionChapters = list
            currentChapterTitle = list[idx].title
        } else if let saved = try? progressRepo?.fetchReadingProgress(bookID: currentBook.id),
                  let idx = list.firstIndex(where: { $0.id == saved.chapterID }) {
            currentChapterID = list[idx].id
            currentChapterTitle = list[idx].title
        }
    }

    /// 保存的统一位置是否落在当前正在朗读（暂停）的同一段上。
    private func isCurrentSegment(_ saved: ReadingLocator?) -> Bool {
        guard let saved, let currentCursor = cursor, saved.chapterID == currentChapterID, !segments.isEmpty else { return false }
        let index = SpeechLocatorResolver.segmentIndex(for: saved, in: segments) ?? -1
        return index == currentCursor.currentIndex
    }

    // MARK: - 语速 / 音色 / 自动下一章 / 定时

    /// 设置倍速（0.5…2.0，步进 0.05）。播放中立即以新语速从当前段开头重读；暂停中只保存。
    func setRate(_ newValue: Double) {
        let snapped = SpeechRateMapper.snapMultiplier(newValue)
        guard snapped != rate else { return }
        rate = snapped
        persistDefaults()
        writeSettingsOnly()
        if state == .playing, let segment = cursor?.current {
            updatePublishedSegment(segment, offsetInSegment: speakRangeOffset)
            updateNowPlaying(isPlaying: true, force: true)
            restartCurrentSegmentFromStart()
        } else {
            if let segment = cursor?.current {
                updatePublishedSegment(segment, offsetInSegment: speakRangeOffset)
            }
            updateNowPlaying(isPlaying: false, force: true)
        }
    }

    /// 切换音色：播放中立即从当前段开头重读；暂停中只保存。`didFallBack` 由下次朗读时处理。
    func selectVoice(_ option: VoiceOption) {
        guard voiceID != option.id else { return }
        voiceID = option.id
        voiceName = option.name
        refreshVoiceOptions()
        voiceName = option.name
        persistDefaults()
        writeSettingsOnly()
        if state == .playing {
            updateNowPlaying(isPlaying: true, force: true)
            restartCurrentSegmentFromStart()
        } else {
            estimator.reset()
            updateNowPlaying(isPlaying: false, force: true)
        }
    }

    /// 本章读完是否自动进入下一章。
    func setAutoNext(_ value: Bool) {
        guard autoNext != value else { return }
        autoNext = value
        persistDefaults()
        writeSettingsOnly()
    }

    /// 设置 / 取消定时停止（15 / 30 / 60 分钟；nil 为关闭）。暂停时计时继续走壁钟。
    func setSleepTimer(minutes: Int?) {
        if let minutes {
            let valid = [15, 30, 60].contains(minutes) ? minutes : 15
            sleepTimerMinutes = valid
            if state != .idle {
                sleepTimer.start(minutes: valid)
                sleepTimerRemaining = sleepTimer.remainingSeconds
            }
            persistDefaults()
            writeSettingsOnly()
        } else {
            sleepTimer.cancel()
            sleepTimerMinutes = nil
            sleepTimerRemaining = nil
            persistDefaults()
            writeSettingsOnly()
        }
    }

    /// 播放中改语速 / 音色：从当前段开头按新设置重读（系统 TTS 不能保留句内位置）。
    private func restartCurrentSegmentFromStart() {
        guard state == .playing, let segment = cursor?.current else { return }
        speakRangeOffset = 0
        updatePublishedSegment(segment, offsetInSegment: 0)
        flushLocator(locatorForSegment(segment, offsetInSegment: 0))
        beginSpeakingCurrentSegment()
    }

    // MARK: - 定时到点

    private func handleTimerFired() {
        sleepTimerRemaining = nil
        switch state {
        case .playing:
            pauseForReason(.timerFired)
        case .loading:
            generation += 1
            endBackgroundTask()
            cancelWatchdog()
            pendingUtterance = nil
            state = .paused(.timerFired)
            isDormant = false
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
            notice = "定时已到，已暂停播放。"
        case .paused:
            notice = "定时结束。"
        default:
            break
        }
    }

    // MARK: - 远程命令

    private func handleRemotePlay() {
        switch state {
        case .paused, .failed, .finishedBook:
            resume()
        default:
            break
        }
    }

    private func handleRemotePause() {
        guard state == .playing || state == .loading else { return }
        pause(reason: .user)
    }

    private func handleRemoteToggle() {
        if state == .playing || state == .loading {
            pause(reason: .user)
        } else {
            resume()
        }
    }

    // MARK: - 中断 / 路由 / 媒体服务重置

    private func handleInterruption(_ event: AudioSessionCoordinator.InterruptionEvent) {
        switch event {
        case .began:
            if state == .playing {
                pauseForReason(.interruption)
            } else if state == .loading {
                wasPlayingBeforeInterruption = true
                pause(reason: .interruption)
            }
        case let .ended(shouldResume):
            let wasPlaying = wasPlayingBeforeInterruption
            wasPlayingBeforeInterruption = false
            guard shouldResume, wasPlaying, case .paused(.interruption) = state else {
                // 没有 .shouldResume 或用户已手动暂停 / 定时已到：保持暂停，等用户点继续
                updateNowPlaying(isPlaying: false, force: true)
                return
            }
            resumeAfterInterruption()
        }
    }

    private func resumeAfterInterruption() {
        do {
            try audioSession.activate()
        } catch {
            notice = "中断已结束，但无法重新启用音频播放；请点继续重试。"
            updateNowPlaying(isPlaying: false, force: true)
            return
        }
        if currentUtterance != nil, synthesizer.isPaused, synthesizer.continueSpeaking() {
            state = .playing
            segmentStartedAt = Date().timeIntervalSince1970
            timeoutRetryCount = 0
            if let segment = cursor?.current {
                updatePublishedSegment(segment, offsetInSegment: speakRangeOffset)
            }
            updateNowPlaying(isPlaying: true, force: true)
            updateRemoteCommands()
            return
        }
        rebuildFromCurrentSegment()
    }

    private func handleRouteChange(_ event: AudioSessionCoordinator.RouteEvent) {
        switch event {
        case .oldDeviceUnavailable:
            // 耳机拔出 / 蓝牙断开：按 Apple 建议暂停，且不自动恢复
            guard state == .playing || state == .loading else { return }
            wasPlayingBeforeInterruption = false
            if state == .playing {
                pauseForReason(.routeChanged)
            } else {
                pause(reason: .routeChanged)
            }
        case .other:
            updateNowPlaying(isPlaying: state == .playing, force: true)
        }
    }

    private func handleMediaServicesReset() {
        let wasPlaying = state == .playing || state == .loading
        var wasPaused = false
        if case .paused = state { wasPaused = true }
        flushCurrentPositionNow()
        cancelWatchdog()
        cancelTrailingFlush()
        pendingUtterance = nil
        currentUtterance = nil
        rebuildSynthesizer()
        wasPlayingBeforeInterruption = false
        timeoutRetryCount = 0
        guard wasPlaying || wasPaused, book != nil else { return }
        if wasPlaying {
            do {
                try audioSession.activate()
            } catch {
                state = .paused(.mediaServicesReset)
                isDormant = false
                updateNowPlaying(isPlaying: false, force: true)
                updateRemoteCommands()
                notice = "音频服务已重置，无法自动恢复；请点继续重试。"
                return
            }
            rebuildFromCurrentSegment()
        } else {
            state = .paused(.mediaServicesReset)
            isDormant = false
            updateNowPlaying(isPlaying: false, force: true)
            updateRemoteCommands()
        }
    }

    private func rebuildSynthesizer() {
        synthesizerOwner.synthesizer.delegate = nil
        let fresh = AVSpeechSynthesizer()
        fresh.delegate = self
        synthesizerOwner.synthesizer = fresh
    }

    // MARK: - 预取

    /// 当前段进入本章后 20%，或剩余 ≤ 10 段时，若开启自动下一章且下一章未缓存则低优先级预取（失败静默）。
    private func checkPrefetch(for segment: SpeechSegment) {
        guard autoNext, let currentBook = book, let contentService else { return }
        guard let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }), idx + 1 < sessionChapters.count else { return }
        let next = sessionChapters[idx + 1]
        guard next.cacheState != .cached, prefetchedChapterID != next.id else { return }
        guard let currentCursor = cursor else { return }
        let total = currentCursor.totalUTF16Length
        let completed = currentCursor.completedUTF16Length
        let reachedTwentyPercent = total > 0 && Double(completed) / Double(total) >= 0.2
        let remaining = max(segments.count - 1 - currentCursor.currentIndex, 0)
        guard reachedTwentyPercent || remaining <= 10 else { return }
        prefetchedChapterID = next.id
        _ = segment
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            await contentService.prefetch(bookID: currentBook.id, chapterID: next.id, now: Date().timeIntervalSince1970)
            guard let self, !Task.isCancelled else { return }
            if let repo = self.chaptersRepo, let list = try? repo.fetch(bookID: currentBook.id) {
                self.sessionChapters = list
            }
            self.enforceCacheLimit(protectedBookID: currentBook.id)
        }
    }

    private func enforceCacheLimit(protectedBookID: String) {
        guard let cacheService else { return }
        let stored = defaults?.integer(forKey: Keys.cacheLimitBytes) ?? 0
        let limit = stored > 0 ? stored : CacheService.defaultLimitBytes
        _ = try? cacheService.enforceLimit(maxBytes: limit, protectedBookID: protectedBookID)
    }

    // MARK: - 发布与落盘

    private func updatePublishedSegment(_ segment: SpeechSegment, offsetInSegment: Int) {
        let clamped = min(max(offsetInSegment, 0), segment.utf16Length)
        currentSegment = segment
        speakRangeOffset = clamped
        if let currentCursor = cursor {
            segmentIndex = currentCursor.currentIndex
            segmentCount = max(segments.count, 1)
        }
        currentLocator = locatorForSegment(segment, offsetInSegment: clamped)
        let total = cursor?.totalUTF16Length ?? SpeechQueueBuilder.totalUTF16Length(of: segments)
        let completed = cursor?.completedUTF16Length ?? 0
        let duration = estimator.estimatedDuration(utf16Length: total, multiplier: rate)
        let elapsed = estimator.estimatedElapsed(completedUTF16: completed, currentUTF16: clamped, multiplier: rate)
        estimatedDuration = max(duration, 0)
        estimatedElapsed = min(max(elapsed, 0), max(duration, 0))
        progress = estimator.estimatedProgress(completedUTF16: completed, currentUTF16: clamped, totalUTF16: total)
        lastUIPublishAt = Date().timeIntervalSince1970
    }

    private func locatorForSegment(_ segment: SpeechSegment, offsetInSegment: Int = 0) -> ReadingLocator {
        let chapterID = currentChapterID ?? ""
        let chapterIndex: Int
        if let idx = sessionChapters.firstIndex(where: { $0.id == chapterID }) {
            chapterIndex = sessionChapters[idx].index
        } else {
            chapterIndex = 0
        }
        return SpeechLocatorResolver.locator(
            for: segment,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            offsetInSegment: offsetInSegment
        )
    }

    /// 立即落盘当前位置（并取消尚未执行的尾随写）。
    private func flushLocator(_ locator: ReadingLocator) {
        pendingFlushLocator = nil
        trailingFlushTask?.cancel()
        trailingFlushTask = nil
        guard let currentBook = book, let progressRepo else { return }
        _ = try? progressRepo.updateLocator(
            bookID: currentBook.id,
            locator: locator,
            mode: .listen,
            at: Date().timeIntervalSince1970,
            listeningSettings: currentSettings()
        )
    }

    /// 播放中尾随节流：约 2 秒写一次。
    private func scheduleTrailingFlush(_ locator: ReadingLocator) {
        pendingFlushLocator = locator
        guard trailingFlushTask == nil else { return }
        trailingFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.trailingFlushTask = nil
            guard let pending = self.pendingFlushLocator else { return }
            self.pendingFlushLocator = nil
            guard let currentBook = self.book, let progressRepo = self.progressRepo else { return }
            _ = try? progressRepo.updateLocator(
                bookID: currentBook.id,
                locator: pending,
                mode: .listen,
                at: Date().timeIntervalSince1970,
                listeningSettings: self.currentSettings()
            )
        }
    }

    private func cancelTrailingFlush() {
        pendingFlushLocator = nil
        trailingFlushTask?.cancel()
        trailingFlushTask = nil
    }

    private func flushCurrentPositionNow() {
        guard let segment = cursor?.current else { return }
        flushLocator(locatorForSegment(segment, offsetInSegment: speakRangeOffset))
    }

    /// 只更新听书设置（语速 / 音色 / 自动下一章 / 定时档位），不改位置。
    private func writeSettingsOnly() {
        guard let currentBook = book, let progressRepo else { return }
        _ = try? progressRepo.updateListeningSettings(
            bookID: currentBook.id,
            settings: currentSettings(),
            at: Date().timeIntervalSince1970
        )
    }

    // MARK: - 锁屏 / 远程命令状态

    private func updateNowPlaying(isPlaying: Bool, force: Bool) {
        guard let currentBook = book else {
            nowPlaying.clear()
            return
        }
        let now = Date().timeIntervalSince1970
        if !force, now - lastNowPlayingAt < 0.9 { return }
        lastNowPlayingAt = now

        let total = cursor?.totalUTF16Length ?? SpeechQueueBuilder.totalUTF16Length(of: segments)
        let completed = cursor?.completedUTF16Length ?? 0
        let duration = max(estimator.estimatedDuration(utf16Length: total, multiplier: rate), 0)
        let elapsedRaw = estimator.estimatedElapsed(completedUTF16: completed, currentUTF16: speakRangeOffset, multiplier: rate)
        let elapsed = min(max(elapsedRaw, 0), max(duration, 0))
        let artwork = currentBook.coverPath.flatMap { coverStore?.loadImage(fileName: $0) }
        let author = (currentBook.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let album = author.isEmpty ? currentBook.sourceName : author
        let artist = currentChapterTitle.isEmpty ? currentBook.title : currentChapterTitle

        nowPlaying.update(NowPlayingCoordinator.Info(
            title: currentBook.title,
            artist: artist,
            albumTitle: album,
            artwork: artwork,
            duration: duration,
            elapsed: elapsed,
            isPlaying: isPlaying
        ))
    }

    private func updateRemoteCommands() {
        guard book != nil, state != .idle, let idx = sessionChapters.firstIndex(where: { $0.id == currentChapterID }) else {
            remote.setEnabled(false, canNext: false, canPrevious: false)
            return
        }
        remote.setEnabled(true, canNext: idx + 1 < sessionChapters.count, canPrevious: idx > 0)
    }

    // MARK: - 错误收尾

    private func fail(_ failure: TTSFailure, pendingAutoNext: String? = nil) {
        cancelWatchdog()
        pendingUtterance = nil
        currentUtterance = nil
        cancelTrailingFlush()
        endBackgroundTask()
        state = .failed(failure)
        pendingAutoNextChapterID = pendingAutoNext
        isDormant = false
        updateNowPlaying(isPlaying: false, force: true)
        updateRemoteCommands()
    }

    // MARK: - 后台任务

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NovelReader.ChapterLoad") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - 辅助

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let appError = error as? AppError, case let .network(failure) = appError, failure.kind == .cancelled {
            return true
        }
        return false
    }
}

// MARK: - AVSpeechSynthesizerDelegate

extension TTSController: AVSpeechSynthesizerDelegate {

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.handleDidStart(utterance)
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in
            self?.handleWillSpeakRange(utterance, range: characterRange)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.handleDidFinish(utterance)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.handleDidCancel(utterance)
        }
    }
}

/// 持有可替换的 `AVSpeechSynthesizer`（媒体服务重置时整体重建）。
@MainActor
final class SynthesizerOwner {
    var synthesizer: AVSpeechSynthesizer

    init() {
        synthesizer = AVSpeechSynthesizer()
    }
}
