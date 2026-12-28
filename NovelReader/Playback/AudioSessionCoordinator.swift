import AVFoundation
import Foundation

/// 音频会话协调器（设计方案 4.6 / 4.7）：配置 `.playback` + `.spokenAudio`，激活 / 停用会话，
/// 监听系统中断、路由变化与媒体服务重置，并把事件切回主 Actor 回调。
@MainActor
final class AudioSessionCoordinator {

    enum InterruptionEvent: Equatable {
        case began
        case ended(shouldResume: Bool)
    }

    enum RouteEvent: Equatable {
        /// 旧音频设备断开 / 耳机拔出：应暂停且不自动恢复。
        case oldDeviceUnavailable
        /// 新设备接入、路由配置变化等：不改变播放状态。
        case other
    }

    var onInterruption: ((InterruptionEvent) -> Void)?
    var onRouteChange: ((RouteEvent) -> Void)?
    var onMediaServicesReset: (() -> Void)?

    private let session: AVAudioSession
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(session: AVAudioSession = AVAudioSession.sharedInstance(), center: NotificationCenter = .default) {
        self.session = session
        self.center = center
    }

    /// 启动时注册一次系统通知监听（重复调用无副作用）。
    func startObserving() {
        guard tokens.isEmpty else { return }
        let center = self.center

        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo
            let rawType = (info?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
            let rawOptions = (info?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                switch type {
                case .began:
                    self.onInterruption?(.began)
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                    self.onInterruption?(.ended(shouldResume: options.contains(.shouldResume)))
                @unknown default:
                    break
                }
            }
        }
        tokens.append(interruption)

        let route = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawReason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
                self.onRouteChange?(reason == .oldDeviceUnavailable ? .oldDeviceUnavailable : .other)
            }
        }
        tokens.append(route)

        let reset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onMediaServicesReset?()
            }
        }
        tokens.append(reset)
    }

    func stopObserving() {
        for token in tokens {
            center.removeObserver(token)
        }
        tokens.removeAll()
    }

    /// `.playback` + `.spokenAudio`；保留蓝牙 A2DP 与 HFP（部分蓝牙耳机 / 车机需要 HFP）。
    /// 注：iOS 18 SDK 及更早版本里 HFP 选项名为 `.allowBluetooth`（新 SDK 才更名，部署目标 iOS 16 用旧名兼容）。
    func configureCategory() throws {
        try session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP, .allowBluetooth])
    }

    /// 配置分类并激活会话（开始 / 恢复播放前调用）。
    func activate() throws {
        try configureCategory()
        try session.setActive(true)
    }

    /// 停止听书时释放会话（通知其他 App 恢复播放）；暂停时保持激活以便锁屏“播放”即时恢复。
    func deactivate() {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 当前输出端口是否为蓝牙（展示用，可选）。
    var isBluetoothOutput: Bool {
        session.currentRoute.outputs.contains { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE }
    }
}
