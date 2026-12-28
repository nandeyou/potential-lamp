import Foundation
import MediaPlayer
import UIKit

/// 锁屏 / 控制中心信息（设计方案 4.6）。
///
/// - 标题 = 书名；艺术家 = 当前章节名；专辑 = 作者（无作者用书源名）；封面 = 本地封面（无则不填）；
/// - 时长与已播时间为估算值（把倍速折算进时长，速率固定填 1.0 / 0.0，避免锁屏进度两倍速前进）；
/// - `changePlaybackPositionCommand` 由 `RemoteCommandCoordinator` 禁用，因此不提供拖动。
@MainActor
final class NowPlayingCoordinator {

    struct Info {
        var title: String
        var artist: String
        var albumTitle: String
        var artwork: UIImage?
        var duration: Double
        var elapsed: Double
        var isPlaying: Bool
    }

    private var cachedArtwork: (image: UIImage, artwork: MPMediaItemArtwork)?

    func update(_ info: Info) {
        let duration = max(info.duration, 0)
        var dictionary: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPMediaItemPropertyArtist: info.artist,
            MPMediaItemPropertyAlbumTitle: info.albumTitle,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: min(max(info.elapsed, 0), max(duration, 0)),
            MPNowPlayingInfoPropertyPlaybackRate: info.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let image = info.artwork {
            if let cached = cachedArtwork, cached.image === image {
                dictionary[MPMediaItemPropertyArtwork] = cached.artwork
            } else {
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                cachedArtwork = (image, artwork)
                dictionary[MPMediaItemPropertyArtwork] = artwork
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = dictionary
    }

    /// 停止听书时清空锁屏 / 控制中心信息，避免残留幽灵控制。
    func clear() {
        cachedArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
