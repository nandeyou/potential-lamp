import SwiftUI
import NovelKit

/// 阅读设置面板（RD-02 / RD-06 / HC-03）：字号 14–32、行距 1.2–2.0、四种主题与跟随系统、自动预取开关；
/// 修改立即生效并持久化到 `UserDefaults`。
struct ReaderSettingsSheet: View {

    @EnvironmentObject private var settings: ReaderSettingsStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        NavigationStack {
            Form {
                Section("预览") {
                    previewCard
                }

                Section("字号（14–32，默认 18）") {
                    HStack(spacing: 10) {
                        Text("14")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $settings.fontSize, in: ReaderSettingsStore.fontSizeRange, step: 1)
                            .accessibilityLabel("字号")
                        Text("32")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(Int(settings.fontSize))")
                            .font(.footnote.monospacedDigit())
                            .frame(width: 32, alignment: .trailing)
                    }
                }

                Section("行距（1.2–2.0，默认 1.6）") {
                    HStack(spacing: 10) {
                        Text("1.2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $settings.lineSpacing, in: ReaderSettingsStore.lineSpacingRange, step: 0.1)
                            .accessibilityLabel("行距")
                        Text("2.0")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f", settings.lineSpacing))
                            .font(.footnote.monospacedDigit())
                            .frame(width: 32, alignment: .trailing)
                    }
                }

                Section {
                    Toggle("跟随系统深浅色", isOn: $settings.followSystem)
                    Picker("主题", selection: $settings.theme) {
                        ForEach(ReaderTheme.allCases) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(settings.followSystem)
                    .opacity(settings.followSystem ? 0.45 : 1)
                } header: {
                    Text("主题与深浅色")
                } footer: {
                    Text(settings.followSystem
                         ? "跟随系统：浅色使用纸白，深色使用夜间黑。"
                         : "手动指定主题（纸白 / 护眼黄 / 豆沙绿 / 夜间黑），立即生效并在重开后保留。")
                }

                Section("缓存与预取") {
                    Toggle("自动预取下一章", isOn: $settings.autoPrefetchNext)
                    Text("开启后接近章末时自动拉取并缓存下一章；预取失败不影响当前章，也不会覆盖已有缓存。缓存上限可在“设置 → 历史与缓存”中调整（当前 \(settings.cacheLimitText)）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button("恢复默认设置") {
                        settings.fontSize = ReaderSettingsStore.defaultFontSize
                        settings.lineSpacing = ReaderSettingsStore.defaultLineSpacing
                        settings.theme = .paper
                        settings.followSystem = false
                        settings.autoPrefetchNext = true
                    }
                } footer: {
                    Text("阅读设置只保存在本机，不会上传。")
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var previewCard: some View {
        let theme = settings.effectiveTheme(systemDark: systemScheme == .dark)
        return Text("夜色像一块被反复擦拭的玻璃，贴在星海小镇的上空。少年提着一盏旧灯，沿着石阶慢慢走向海边。")
            .font(.system(size: CGFloat(settings.fontSize)))
            .lineSpacing(max(0, CGFloat(settings.fontSize) * CGFloat(settings.lineSpacing - 1.2)))
            .foregroundColor(theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            .listRowBackground(Color.clear)
    }
}
