import Foundation

/// 运行时书源：把 `BookSource` 记录中的列解码为强类型，并推导 `queryCharset` 缺省值（设计方案 3.2 / 3.3 缺省规则）。
///
/// 引擎只依赖这个结构，不直接碰数据库；书源记录本身已经过 `SourceValidator` 校验，这里仍对 JSON 列解码失败做兜底归类（`AppError.parsing`）。
public struct ResolvedSource: Sendable {

    public let id: String
    public let name: String
    public let charset: SourceCharset
    /// 关键字编码字符集：`queryCharset` 缺省时，`charset` 为 gbk / gb18030 则沿用，否则 utf-8。
    public let queryCharset: KeywordCharset
    /// `baseUrl` 字符串（原样保留，供 `search.detailUrl` 相对解析基准使用）。
    public let baseURLString: String
    public let searchURLTemplate: String
    public let headers: [String: String]
    public let request: SourceRequest
    public let rules: SourceRules

    public init(_ record: BookSource) throws {
        let decoder = JSONDecoder()
        do {
            rules = try decoder.decode(SourceRules.self, from: Data(record.rulesJSON.utf8))
            headers = try decoder.decode([String: String].self, from: Data(record.headersJSON.utf8))
            request = try decoder.decode(SourceRequest.self, from: Data(record.requestJSON.utf8))
        } catch {
            throw AppError.parsing("书源 \(record.id) 的规则 / 请求配置无法解码：\(error)")
        }
        guard let base = URL(string: record.baseURL),
              let scheme = base.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = base.host, !host.isEmpty
        else {
            throw AppError.parsing("书源 \(record.id) 的 baseUrl 非法：\(record.baseURL)")
        }
        id = record.id
        name = record.name
        charset = record.charset
        queryCharset = record.queryCharset ?? Self.defaultQueryCharset(for: record.charset)
        baseURLString = record.baseURL
        searchURLTemplate = record.searchURL
    }

    /// Schema 的 `queryCharset` 缺省规则。
    public static func defaultQueryCharset(for charset: SourceCharset) -> KeywordCharset {
        switch charset {
        case .gbk:
            return .gbk
        case .gb18030:
            return .gb18030
        case .utf8, .auto:
            return .utf8
        }
    }
}
