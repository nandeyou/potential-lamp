import Foundation
import SwiftUI
import NovelKit

/// 阅读与缓存相关的本地设置（设计方案 RD-02 / HC-03 / HC-04），用 `UserDefaults` 持久化：
/// 字号 14–32（默认 18）、行距 1.2–2.0（默认 1.6）、四种主题、是否跟随系统深浅色、
/// 下一章预取开关（默认开启）、缓存上限 50 / 100 / 300 MB（默认 100 MB）。
final class ReaderSettingsStore: ObservableObject {

    static let fontSizeRange: ClosedRange<Double> = 14...32
    static let lineSpacingRange: ClosedRange<Double> = 1.2...2.0
    static let defaultFontSize: Double = 18
    static let defaultLineSpacing: Double = 1.6

    private let defaults: UserDefaults

    @Published var fontSize: Double {
        didSet {
            let clamped = min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            defaults.set(fontSize, forKey: Keys.fontSize)
        }
    }

    @Published var lineSpacing: Double {
        didSet {
            let clamped = min(max(lineSpacing, Self.lineSpacingRange.lowerBound), Self.lineSpacingRange.upperBound)
            if clamped != lineSpacing {
                lineSpacing = clamped
                return
            }
            defaults.set(lineSpacing, forKey: Keys.lineSpacing)
        }
    }

    @Published var theme: ReaderTheme {
        didSet { defaults.set(theme.rawValue, forKey: Keys.theme) }
    }

    /// true 时跟随系统深浅色（浅色 = 纸白，深色 = 夜间黑），忽略 `theme` 的手动选择。
    @Published var followSystem: Bool {
        didSet { defaults.set(followSystem, forKey: Keys.followSystem) }
    }

    /// 下一章预取（RD-06，默认开启）。
    @Published var autoPrefetchNext: Bool {
        didSet { defaults.set(autoPrefetchNext, forKey: Keys.autoPrefetchNext) }
    }

    /// 缓存上限（字节）：仅允许 50 / 100 / 300 MB。
    @Published var cacheLimitBytes: Int {
        didSet {
            if !CacheService.limitOptionsBytes.contains(cacheLimitBytes) {
                cacheLimitBytes = CacheService.defaultLimitBytes
                return
            }
            defaults.set(cacheLimitBytes, forKey: Keys.cacheLimitBytes)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedSize = defaults.object(forKey: Keys.fontSize) as? Double ?? Self.defaultFontSize
        self.fontSize = min(max(storedSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        let storedSpacing = defaults.object(forKey: Keys.lineSpacing) as? Double ?? Self.defaultLineSpacing
        self.lineSpacing = min(max(storedSpacing, Self.lineSpacingRange.lowerBound), Self.lineSpacingRange.upperBound)
        let storedTheme = defaults.string(forKey: Keys.theme).flatMap(ReaderTheme.init(rawValue:)) ?? .paper
        self.theme = storedTheme
        self.followSystem = defaults.object(forKey: Keys.followSystem) as? Bool ?? false
        self.autoPrefetchNext = defaults.object(forKey: Keys.autoPrefetchNext) as? Bool ?? true
        let storedLimit = defaults.object(forKey: Keys.cacheLimitBytes) as? Int ?? CacheService.defaultLimitBytes
        self.cacheLimitBytes = CacheService.limitOptionsBytes.contains(storedLimit) ? storedLimit : CacheService.defaultLimitBytes
    }

    /// 当前生效主题（结合系统深浅色与“跟随系统”开关）。
    func effectiveTheme(systemDark: Bool) -> ReaderTheme {
        ReaderTheme.effective(theme: theme, followSystem: followSystem, systemDark: systemDark)
    }

    /// 阅读页使用的配色方案：跟随系统时为 nil（不覆盖系统），手动指定时按主题深浅强制。
    var preferredColorScheme: ColorScheme? {
        guard !followSystem else { return nil }
        return theme.isDark ? .dark : .light
    }

    var cacheLimitText: String {
        ByteCountFormatter.string(fromByteCount: Int64(cacheLimitBytes), countStyle: .file)
    }

    private enum Keys {
        static let fontSize = "reader.fontSize"
        static let lineSpacing = "reader.lineSpacing"
        static let theme = "reader.theme"
        static let followSystem = "reader.followSystem"
        static let autoPrefetchNext = "reader.autoPrefetchNext"
        static let cacheLimitBytes = "cache.limitBytes"
    }
}
