import SwiftUI

/// 主题常量：暖棕主色 + 纸张/墨水色，供各页面共用。
enum AppTheme {

    /// 主色：暖棕（浅色/深色由 Assets 的 AccentColor 提供，这里用于自绘元素）。
    static let accent = Color(red: 0.48, green: 0.34, blue: 0.24)
    /// 阅读纸张底色。
    static let paper = Color(red: 0.97, green: 0.95, blue: 0.91)
    /// 墨色文字。
    static let ink = Color(red: 0.16, green: 0.14, blue: 0.12)

    static let cornerRadius: CGFloat = 12
    static let pagePadding: CGFloat = 20
}

extension View {

    /// 卡片样式：圆角 + 分组背景 + 内边距。
    func cardStyle() -> some View {
        self
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
            )
    }
}
