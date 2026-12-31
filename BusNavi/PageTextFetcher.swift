import Foundation
import UIKit
import WebKit

/// 公式ページを見えないところで読み込み、表示された文字（innerText）だけを取り出す。
/// 画面にWebページは一切出さない。
@MainActor
final class PageTextFetcher: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?

    /// 見えないWebViewを同時にたくさん開くと画面が固まるので、同時に開くのは3つまで
    private static let maxOpen = 3
    private static var openCount = 0
    private static var waiting: [CheckedContinuation<Void, Never>] = []
    private static func acquire() async {
        if openCount < maxOpen { openCount += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private static func release() {
        if waiting.isEmpty { openCount -= 1 } else { waiting.removeFirst().resume() }
    }

    private var loadError: Error?

    /// 画像・フォント・動画は読まない（文字だけあればよいので速くする）
    private static var ruleList: WKContentRuleList?
    private static func rules() async -> WKContentRuleList? {
        if let r = ruleList { return r }
        let json = #"[{"trigger":{"url-filter":".*","resource-type":["image","font","media"]},"action":{"type":"block"}}]"#
        let r = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "textOnly", encodedContentRuleList: json)
        ruleList = r
        return r
    }

    /// markers のどれかが出てきたら、ページの読み込み完了を待たずにすぐ返す（最大 timeout 秒）
    func fetchText(_ url: URL, markers: [String], timeout: Double = 12) async throws -> String {
        await Self.acquire()
        defer { Self.release() }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if let r = await Self.rules() { config.userContentController.add(r) }
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.navigationDelegate = self
        // JavaScriptが止められないよう、見えない状態でウィンドウに付けておく
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.windows.first }
            .first
        window?.insertSubview(wv, at: 0)
        webView = wv
        defer {
            wv.stopLoading()
            wv.removeFromSuperview()
            webView = nil
        }

        wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))

        let start = Date()
        var text = ""
        while Date().timeIntervalSince(start) < timeout {
            try await Task.sleep(nanoseconds: 250_000_000)
            if let e = loadError { throw e }
            let r = try? await wv.evaluateJavaScript("document.body ? document.body.innerText : ''")
            text = (r as? String) ?? ""
            if markers.contains(where: { text.contains($0) }) {
                // 一覧の残りが描かれるのを少しだけ待つ
                try await Task.sleep(nanoseconds: 300_000_000)
                let r2 = try? await wv.evaluateJavaScript("document.body ? document.body.innerText : ''")
                return (r2 as? String) ?? text
            }
        }
        return text
    }

    /// ページを読み込み、markers が出たら js（async 関数の中身）を走らせて結果を返す
    func run(_ url: URL, markers: [String], js: String, timeout: Double = 15) async -> Any? {
        await Self.acquire()
        defer { Self.release() }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if let r = await Self.rules() { config.userContentController.add(r) }
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.navigationDelegate = self
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.windows.first }
            .first
        window?.insertSubview(wv, at: 0)
        webView = wv
        defer {
            wv.stopLoading()
            wv.removeFromSuperview()
            webView = nil
        }
        wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if loadError != nil { return nil }
            let r = try? await wv.evaluateJavaScript("document.body ? document.body.innerText : ''")
            let text = (r as? String) ?? ""
            if markers.contains(where: { text.contains($0) }) {
                try? await Task.sleep(nanoseconds: 300_000_000)
                return try? await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(nil)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(error)
    }
    private func finish(_ error: Error?) {
        if let error, (error as NSError).code != NSURLErrorCancelled { loadError = error }
    }
}
