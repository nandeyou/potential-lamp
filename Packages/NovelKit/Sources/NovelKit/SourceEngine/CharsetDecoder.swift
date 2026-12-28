import Foundation

/// 解码结果（设计方案 3.4 第 1 步）。
public struct DecodedText: Equatable, Sendable {
    /// 解码后的文本。
    public let text: String
    /// 实际使用的编码："utf-8"、"utf-8 (BOM)"、"gb18030"、"utf-16" 等。
    public let encodingLabel: String
    /// U+FFFD 替换字符占全部 Unicode 标量的比例（0…1）；> 0.05 时可考虑回退重试。
    public let replacementRatio: Double

    public init(text: String, encodingLabel: String, replacementRatio: Double) {
        self.text = text
        self.encodingLabel = encodingLabel
        self.replacementRatio = replacementRatio
    }
}

/// 响应字节 → 文本（设计方案 3.4 第 1 步）。
///
/// 固定决策链（`charset == .auto` 时）：UTF-8 BOM → HTTP `Content-Type` → HTML `<meta>` → UTF-8（严格）→ GB18030。
/// 明确指定 `utf-8` / `gbk` / `gb18030` 时直接按该编码解码；解码失败或有非法字节时用替换字符兜底并统计比例。
/// GBK 统一按 GB18030 解码（GBK 的严格超集）。
public enum CharsetDecoder {

    /// GB18030 / GBK 的 `String.Encoding`（CoreFoundation 的 GB_18030_2000）。
    public static let gb18030Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    )

    /// U+FFFD 比例超过该值时视为“解码可疑”，调用方可回退重试（设计方案 7.2）。
    public static let suspiciousReplacementRatio = 0.05

    public static func decode(
        _ data: Data,
        charset: SourceCharset,
        contentTypeHeader: String? = nil,
        metaSniffByteLimit: Int = 4096
    ) -> DecodedText {
        switch charset {
        case .utf8:
            return decodeUTF8(data, label: "utf-8")
        case .gbk:
            return decodeGB18030(data, label: "gbk")
        case .gb18030:
            return decodeGB18030(data, label: "gb18030")
        case .auto:
            return decodeAuto(data, contentTypeHeader: contentTypeHeader, sniffLimit: metaSniffByteLimit)
        }
    }

    // MARK: - 自动检测

    private static func decodeAuto(_ data: Data, contentTypeHeader: String?, sniffLimit: Int) -> DecodedText {
        let bytes = [UInt8](data.prefix(4))
        // 1) BOM
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return decodeUTF8(data.dropFirst(3), label: "utf-8 (BOM)")
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return decodeUTF16(data.dropFirst(2), bigEndian: false)
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return decodeUTF16(data.dropFirst(2), bigEndian: true)
        }
        // 2) HTTP Content-Type
        if let header = contentTypeHeader, let label = charsetLabel(in: header, requireCharsetKeyword: true) {
            return decode(data, explicitLabel: label)
        }
        // 3) HTML <meta>
        let head = String(data: data.prefix(sniffLimit), encoding: .isoLatin1) ?? ""
        if let label = charsetLabel(in: head, requireCharsetKeyword: false) {
            return decode(data, explicitLabel: label)
        }
        // 4) 严格 UTF-8
        if let text = String(data: data, encoding: .utf8) {
            return DecodedText(text: text, encodingLabel: "utf-8", replacementRatio: 0)
        }
        // 5) GB18030
        return decodeGB18030(data, label: "gb18030")
    }

    private static func decode(_ data: Data, explicitLabel label: String) -> DecodedText {
        switch label {
        case "utf-8":
            return decodeUTF8(data, label: "utf-8")
        case "utf-16":
            // 无 BOM 的 UTF-16（仅可能来自 meta / Content-Type 声明）：交给系统按本机字节序 + BOM 识别。
            if let text = String(data: data, encoding: .utf16) {
                return DecodedText(text: text, encodingLabel: "utf-16", replacementRatio: replacementRatio(of: text))
            }
            return decodeGB18030(data, label: "gb18030")
        default:
            return decodeGB18030(data, label: label)
        }
    }

    // MARK: - 具体编码

    private static func decodeUTF8(_ data: Data, label: String) -> DecodedText {
        if let text = String(data: data, encoding: .utf8) {
            return DecodedText(text: text, encodingLabel: label, replacementRatio: 0)
        }
        let text = String(decoding: data, as: UTF8.self)
        return DecodedText(text: text, encodingLabel: label, replacementRatio: replacementRatio(of: text))
    }

    private static func decodeGB18030(_ data: Data, label: String) -> DecodedText {
        if let text = String(data: data, encoding: gb18030Encoding) {
            return DecodedText(text: text, encodingLabel: label, replacementRatio: 0)
        }
        // 含非法字节：用 lossy 方式（按 UTF-8 逐字节替换）兜底，保证流程不崩。
        let text = String(decoding: data, as: UTF8.self)
        return DecodedText(text: text, encodingLabel: label, replacementRatio: replacementRatio(of: text))
    }

    private static func decodeUTF16(_ data: Data, bigEndian: Bool) -> DecodedText {
        let text = String(data: data, encoding: bigEndian ? .utf16BigEndian : .utf16LittleEndian)
            ?? String(decoding: data, as: UTF8.self)
        return DecodedText(text: text, encodingLabel: "utf-16", replacementRatio: replacementRatio(of: text))
    }

    private static func replacementRatio(of text: String) -> Double {
        let scalars = text.unicodeScalars
        guard !scalars.isEmpty else { return 0 }
        let replacements = scalars.reduce(0) { $0 + ($1 == "\u{FFFD}" ? 1 : 0) }
        return Double(replacements) / Double(scalars.count)
    }

    // MARK: - 标签识别

    /// 从 `Content-Type: text/html; charset=gbk` 或 `<meta charset="gbk">` / `<meta content="text/html; charset=gb2312">` 中取编码标签。
    /// 返回归一化标签："utf-8"、"gb18030"（gbk / gb2312 / gb18030 均归到这里）；无法识别返回 nil。
    static func charsetLabel(in text: String, requireCharsetKeyword: Bool) -> String? {
        let pattern = requireCharsetKeyword
            ? #"charset\s*=\s*["']?\s*([A-Za-z0-9._-]+)"#
            : #"<meta[^>]*charset\s*=\s*["']?\s*([A-Za-z0-9._-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        if requireCharsetKeyword {
            guard let first = matches.first else { return nil }
            return normalizeTag(ns.substring(with: first.range(at: 1)))
        }
        for match in matches {
            if let label = normalizeTag(ns.substring(with: match.range(at: 1))) {
                return label
            }
        }
        return nil
    }

    static func normalizeTag(_ raw: String) -> String? {
        let tag = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if tag == "utf-8" || tag == "utf8" || tag == "utf_8" {
            return "utf-8"
        }
        if tag == "gbk" || tag == "gb2312" || tag == "gb18030" || tag == "gb-2312" || tag == "x-gbk" || tag == "cp936" {
            return "gb18030"
        }
        if tag == "utf-16" || tag == "utf-16le" || tag == "utf-16be" || tag == "utf16" {
            return "utf-16"
        }
        return nil
    }
}
