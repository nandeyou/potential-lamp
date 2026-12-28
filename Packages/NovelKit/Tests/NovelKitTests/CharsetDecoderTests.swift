import XCTest
@testable import NovelKit

/// 响应字节 → 文本解码（设计方案 3.4 第 1 步 / M2 验收：BOM、meta 嗅探、GBK/GB18030、替换字符比例）。
final class CharsetDecoderTests: XCTestCase {

    // MARK: - auto：UTF-8

    func testAutoDecodesPlainUTF8Strictly() {
        let raw = "<html><body><p>你好，星海</p></body></html>"
        let decoded = CharsetDecoder.decode(Data(raw.utf8), charset: .auto)
        XCTAssertEqual(decoded.text, raw)
        XCTAssertEqual(decoded.encodingLabel, "utf-8")
        XCTAssertEqual(decoded.replacementRatio, 0)
    }

    func testAutoDetectsUTF8BOMBeforeEverythingElse() throws {
        let data = try Fixture.data("utf8.html")
        // 夹具确实以 EF BB BF 开头
        XCTAssertEqual([UInt8](data.prefix(3)), [0xEF, 0xBB, 0xBF])

        // 即使 HTTP 头声明了别的编码，BOM 优先级最高
        let decoded = CharsetDecoder.decode(data, charset: .auto, contentTypeHeader: "text/html; charset=gbk")
        XCTAssertEqual(decoded.encodingLabel, "utf-8 (BOM)")
        XCTAssertEqual(decoded.replacementRatio, 0)
        XCTAssertTrue(decoded.text.hasPrefix("<!DOCTYPE html>"), decoded.text.prefix(40).description)
        XCTAssertTrue(decoded.text.contains("你好，世界"))
        XCTAssertFalse(decoded.text.unicodeScalars.contains("\u{FEFF}"))
    }

    // MARK: - auto：GBK / GB18030

    func testAutoSniffsGBKFromMetaTag() throws {
        let data = try Fixture.data("gbk.html")
        // 夹具不是合法 UTF-8
        XCTAssertNil(String(data: data, encoding: .utf8))

        let decoded = CharsetDecoder.decode(data, charset: .auto)
        XCTAssertEqual(decoded.encodingLabel, "gb18030")
        XCTAssertEqual(decoded.replacementRatio, 0)
        XCTAssertTrue(decoded.text.contains("山海旧事"))
        XCTAssertTrue(decoded.text.contains("顾北"))
        XCTAssertTrue(decoded.text.contains("长夜行舟"))
    }

    func testAutoSniffsGB2312AliasFromMetaCharsetAttribute() {
        let raw = "<html><head><meta charset=\"gb2312\"><title>测试</title></head><body>正文</body></html>"
        let data = raw.data(using: CharsetDecoder.gb18030Encoding)!
        let decoded = CharsetDecoder.decode(data, charset: .auto)
        XCTAssertEqual(decoded.encodingLabel, "gb18030")
        XCTAssertTrue(decoded.text.contains("<title>测试</title>"))
        XCTAssertTrue(decoded.text.contains("正文"))
    }

    func testContentTypeHeaderTakesPriorityOverMeta() {
        // 页面 meta 写 gbk，但 HTTP 头声明 utf-8：按头解码（结果必然是乱码并带大量替换字符）
        let data = "<html><head><meta charset=\"gbk\"></head><body>测试内容</body></html>".data(using: CharsetDecoder.gb18030Encoding)!
        let decoded = CharsetDecoder.decode(data, charset: .auto, contentTypeHeader: "text/html; charset=utf-8")
        XCTAssertEqual(decoded.encodingLabel, "utf-8")
        XCTAssertGreaterThan(decoded.replacementRatio, CharsetDecoder.suspiciousReplacementRatio)
        XCTAssertTrue(decoded.text.unicodeScalars.contains("\u{FFFD}"))
    }

    func testContentTypeHeaderGBKDecodesGBKBytes() {
        let data = "测试内容".data(using: CharsetDecoder.gb18030Encoding)!
        let decoded = CharsetDecoder.decode(data, charset: .auto, contentTypeHeader: "text/html; charset=GBK")
        XCTAssertEqual(decoded.encodingLabel, "gb18030")
        XCTAssertEqual(decoded.text, "测试内容")
        XCTAssertEqual(decoded.replacementRatio, 0)
    }

    func testAutoFallsBackToGB18030WhenNoDeclarationAndNotValidUTF8() {
        // 无 BOM、无头、无 meta；不是合法 UTF-8 → GB18030
        let data = "没有任何声明的中文内容".data(using: CharsetDecoder.gb18030Encoding)!
        XCTAssertNil(String(data: data, encoding: .utf8))
        let decoded = CharsetDecoder.decode(data, charset: .auto)
        XCTAssertEqual(decoded.encodingLabel, "gb18030")
        XCTAssertTrue(decoded.text.contains("没有任何声明的中文内容"))
        XCTAssertEqual(decoded.replacementRatio, 0)
    }

    // MARK: - 明确指定的 charset

    func testExplicitGBKAndGB18030Labels() throws {
        let data = try Fixture.data("gbk.html")
        let gbk = CharsetDecoder.decode(data, charset: .gbk)
        XCTAssertEqual(gbk.encodingLabel, "gbk")
        XCTAssertTrue(gbk.text.contains("山海旧事"))

        let gb18030 = CharsetDecoder.decode(data, charset: .gb18030)
        XCTAssertEqual(gb18030.encodingLabel, "gb18030")
        XCTAssertTrue(gb18030.text.contains("山海旧事"))

        // 明确 utf-8 解码 GBK 字节：不抛错，用替换字符兜底并给出高比例
        let wrong = CharsetDecoder.decode(data, charset: .utf8)
        XCTAssertEqual(wrong.encodingLabel, "utf-8")
        XCTAssertGreaterThan(wrong.replacementRatio, CharsetDecoder.suspiciousReplacementRatio)
        XCTAssertTrue(wrong.text.unicodeScalars.contains("\u{FFFD}"))
    }

    func testExplicitGB18030DecodesFourByteCharacter() {
        // U+20000（𠀀）的 GB18030 四字节序列：95 32 82 36，超出 GBK 范围
        let decoded = CharsetDecoder.decode(Data([0x95, 0x32, 0x82, 0x36]), charset: .gb18030)
        XCTAssertEqual(decoded.text, "\u{20000}")
        XCTAssertEqual(decoded.encodingLabel, "gb18030")
        XCTAssertEqual(decoded.replacementRatio, 0)
    }

    func testExplicitUTF8ReportsReplacementRatioForInvalidBytes() {
        let decoded = CharsetDecoder.decode(Data([0x41, 0xFF, 0x42]), charset: .utf8)
        XCTAssertTrue(decoded.text.hasPrefix("A"))
        XCTAssertTrue(decoded.text.hasSuffix("B"))
        XCTAssertTrue(decoded.text.contains("\u{FFFD}"))
        // 3 个字符中 1 个替换字符
        XCTAssertEqual(decoded.replacementRatio, 1.0 / 3.0, accuracy: 0.0001)
    }

    // MARK: - UTF-16 BOM

    func testAutoDecodesUTF16LittleEndianBOM() {
        var data = Data([0xFF, 0xFE])
        data.append("你好，世界".data(using: .utf16LittleEndian)!)
        let decoded = CharsetDecoder.decode(data, charset: .auto)
        XCTAssertEqual(decoded.text, "你好，世界")
        XCTAssertEqual(decoded.encodingLabel, "utf-16")
        XCTAssertEqual(decoded.replacementRatio, 0)
    }

    func testAutoDecodesUTF16BigEndianBOM() {
        var data = Data([0xFE, 0xFF])
        data.append("你好".data(using: .utf16BigEndian)!)
        let decoded = CharsetDecoder.decode(data, charset: .auto)
        XCTAssertEqual(decoded.text, "你好")
        XCTAssertEqual(decoded.encodingLabel, "utf-16")
    }

    // MARK: - 标签归一化

    func testCharsetTagNormalization() {
        XCTAssertEqual(CharsetDecoder.normalizeTag("UTF-8"), "utf-8")
        XCTAssertEqual(CharsetDecoder.normalizeTag("utf8"), "utf-8")
        XCTAssertEqual(CharsetDecoder.normalizeTag("GBK"), "gb18030")
        XCTAssertEqual(CharsetDecoder.normalizeTag("gb2312"), "gb18030")
        XCTAssertEqual(CharsetDecoder.normalizeTag(" X-GBK "), "gb18030")
        XCTAssertEqual(CharsetDecoder.normalizeTag("cp936"), "gb18030")
        XCTAssertEqual(CharsetDecoder.normalizeTag("utf-16le"), "utf-16")
        // 不支持的编码不做猜测
        XCTAssertNil(CharsetDecoder.normalizeTag("big5"))
        XCTAssertNil(CharsetDecoder.normalizeTag("iso-8859-1"))
    }
}
