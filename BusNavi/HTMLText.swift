import Foundation

/// WebViewを使わずに、ページのHTMLを直接取ってきて文字だけにする（神奈中用。中身がHTMLに直接書かれている）
enum HTMLText {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpAdditionalHeaders = ["Accept-Language": "ja"]
        return URLSession(configuration: c)
    }()

    static func fetch(_ url: URL) async throws -> (html: String, text: String) {
        let (data, resp) = try await session.data(from: url)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 {
            throw URLError(.badServerResponse)
        }
        let html = decode(data, response: resp)
        return (html, toText(html))
    }

    static func decode(_ data: Data, response: URLResponse) -> String {
        let name = response.textEncodingName?.lowercased() ?? ""
        if name.contains("utf-8"), let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .shiftJIS) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    /// タグを外して、ブロックの切れ目を改行、表のセルの切れ目をタブにする
    static func toText(_ html: String) -> String {
        var s = html
        s = s.replacingOccurrences(of: #"(?is)<(script|style|noscript)\b.*?</\1>"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?is)<!--.*?-->"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</t[hd]\s*>"#, with: "\t", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<br\s*/?>|</?(p|div|tr|li|h[1-6]|table|tbody|ul|ol|section|dl|dt|dd)\b[^>]*>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"]
        for (k, v) in entities { s = s.replacingOccurrences(of: k, with: v) }
        // 空白を整える
        s = s.replacingOccurrences(of: #"[ \t\r]*\n[ \t\r\n]*"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[ \t]{2,}"#, with: "\t", options: .regularExpression)
        return s
    }
}
