import Foundation
import MediaPlayer

/// 远程命令协调器（设计方案 4.6）：全局只注册一次，闭包弱引用捕获控制器。
///
/// 映射：play / pause / toggle / next / previous；`changePlaybackPositionCommand` 始终禁用（不支持 seek）。
/// 无会话时全部禁用（`setEnabled(false, ...)`）；弱引用失效时回调返回 `.noActionableNowPlayingItem`。
@MainActor
final class RemoteCommandCoordinator {

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onToggle: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?

    private let center: MPRemoteCommandCenter
    private var registered = false

    init(center: MPRemoteCommandCenter = .shared()) {
        self.center = center
    }

    /// 全局只注册一次（重复调用无副作用）；注册后先全部禁用，由控制器按会话状态启用。
    func registerOnce() {
        guard !registered else { return }
        registered = true

        center.playCommand.addTarget { [weak self] _ -> MPRemoteCommandHandlerStatus in
            guard let self else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onPlay?() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ -> MPRemoteCommandHandlerStatus in
            guard let self else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onPause?() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ -> MPRemoteCommandHandlerStatus in
            guard let self else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onToggle?() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ -> MPRemoteCommandHandlerStatus in
            guard let self else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onNext?() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ -> MPRemoteCommandHandlerStatus in
            guard let self else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onPrevious?() }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = false
        setEnabled(false, canNext: false, canPrevious: false)
    }

    /// 按会话状态启用 / 禁用命令；上一章 / 下一章在边界章节禁用。
    func setEnabled(_ enabled: Bool, canNext: Bool, canPrevious: Bool) {
        center.playCommand.isEnabled = enabled
        center.pauseCommand.isEnabled = enabled
        center.togglePlayPauseCommand.isEnabled = enabled
        center.nextTrackCommand.isEnabled = enabled && canNext
        center.previousTrackCommand.isEnabled = enabled && canPrevious
        center.changePlaybackPositionCommand.isEnabled = false
    }
}
