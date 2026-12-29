import Foundation
import UIKit
import WebKit

/// 2社の停留所の一覧。公式ページから1回だけ集めて端末にしまっておき、検索は端末の中だけで行う（速い）。
@MainActor
final class StopDirectory: ObservableObject {
    struct Entry: Codable, Hashable {
        var stop: StopRef
        var reading: String     // ひらがなの読み（推定）
        var initial: String?    // 神奈中の50音の頭文字
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var building = false
    @Published private(set) var message: String?
    @Published private(set) var builtAt: Date?

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("stops.v2.json")
    }
    private struct Saved: Codable { var at: Date; var entries: [Entry] }

    init() {
        if let data = try? Data(contentsOf: fileURL), let s = try? JSONDecoder().decode(Saved.self, from: data) {
            entries = s.entries
            builtAt = s.at
        } else {
            entries = StopCatalog.all.map { Entry(stop: $0, reading: Reading.of($0.name), initial: nil) }
        }
    }

    var needsBuild: Bool { builtAt == nil || Date().timeIntervalSince(builtAt!) > 30 * 86400 }

    // MARK: - 集める

    func build() async {
        guard !building else { return }
        building = true
        message = "停留所の一覧を準備しています（初回だけ、2〜3分ほど）"
        defer { building = false }

        async let k = StopListHarvester().kanachu()
        async let e = StopListHarvester().navi(host: Company.enoden.naviHost!)
        async let so = StopListHarvester().navi(host: Company.sotetsu.naviHost!)
        async let od = StopListHarvester().navi(host: Company.odakyu.naviHost!)
        let kana = await k
        let eno = await e
        let others: [Company: [String]] = [.sotetsu: await so, .odakyu: await od]
        writeLog("停留所", "一覧を作りました: 神奈中 \(kana.count)件・江ノ電 \(eno.count)件・相鉄 \(others[.sotetsu]?.count ?? 0)件・小田急 \(others[.odakyu]?.count ?? 0)件")

        guard !kana.isEmpty || !eno.isEmpty else {
            message = "停留所の一覧を取れませんでした。通信のよいところでもう一度試してください"
            return
        }
        var list = merge(kanachu: kana, enoden: eno)
        for (c, names) in others { mergeNavi(&list, company: c, names: names) }
        // はじめから入っている停留所は必ず残す
        for s in StopCatalog.all where !list.contains(where: { $0.stop.kanachuNo == s.kanachuNo && s.kanachuNo != nil }) {
            list.append(Entry(stop: s, reading: Reading.of(s.name), initial: nil))
        }
        entries = list
        builtAt = Date()
        message = "神奈中 \(kana.count)・江ノ電 \(eno.count)・相鉄 \(others[.sotetsu]?.count ?? 0)・小田急 \(others[.odakyu]?.count ?? 0) の停留所を入れました"
        if let data = try? JSONEncoder().encode(Saved(at: builtAt!, entries: list)) {
            try? data.write(to: fileURL)
        }
    }

    /// 江ノ電バスが走っている市区（同じ名前の神奈中の停留所とまとめる）
    static let enodenAreas = ["横浜市栄区", "横浜市戸塚区", "横浜市港南区", "横浜市泉区", "横浜市金沢区", "鎌倉市", "藤沢市", "茅ケ崎市", "逗子市"]
    /// 名前の違う同じ乗り場
    static let aliases = ["大船駅東口": "大船駅", "藤沢駅北口": "藤沢駅", "戸塚駅東口": "戸塚駅"]

    private func merge(kanachu: [StopListHarvester.KStop], enoden: [String]) -> [Entry] {
        var out: [Entry] = []
        var indexByBase: [String: [Int]] = [:]
        for k in kanachu {
            let (base, area) = splitArea(k.name)
            let ref = StopRef(name: base, area: area, kanachuNo: k.no, enodenName: nil)
            indexByBase[base, default: []].append(out.count)
            out.append(Entry(stop: ref, reading: Reading.of(base), initial: k.initial))
        }
        for e in Set(enoden) {
            let isAlias = Self.aliases[e] != nil
            let base = Self.aliases[e] ?? e
            var merged = false
            for i in indexByBase[base] ?? [] where Self.enodenAreas.contains(out[i].stop.area ?? "") {
                // 名前の違う乗り場（大船駅東口など）は、同じ名前のものより優先する
                if out[i].stop.enodenName == nil || isAlias {
                    out[i].stop.enodenName = e
                    merged = true
                }
            }
            if !merged && !isAlias {
                // 江ノ電だけの停留所として入れる
                out.append(Entry(stop: StopRef(name: e, area: nil, kanachuNo: nil, enodenName: e), reading: Reading.of(e), initial: nil))
            }
        }
        return out
    }

    /// 相鉄・小田急が走っている市区（同じ名前の停留所とまとめる）
    static let naviAreas: [Company: [String]] = [
        .sotetsu: ["横浜市旭区", "横浜市瀬谷区", "横浜市泉区", "横浜市戸塚区", "横浜市保土ケ谷区", "横浜市西区", "横浜市神奈川区",
                   "横浜市緑区", "横浜市栄区", "横浜市港南区", "横浜市南区", "大和市", "藤沢市", "綾瀬市", "海老名市", "座間市"],
        .odakyu: ["川崎市麻生区", "川崎市多摩区", "川崎市宮前区", "川崎市高津区", "川崎市中原区", "横浜市青葉区", "横浜市都筑区", "横浜市緑区"],
    ]

    /// 相鉄・小田急の停留所を、同じ名前の停留所にまとめる（なければ新しく足す）
    private func mergeNavi(_ out: inout [Entry], company c: Company, names: [String]) {
        let areas = Self.naviAreas[c] ?? []
        var byName: [String: [Int]] = [:]
        for (i, e) in out.enumerated() { byName[e.stop.name, default: []].append(i) }
        for n in Set(names) {
            let base = Self.aliases[n] ?? n
            let same = byName[base] ?? []
            // 走っている市区の停留所、市区の分からない停留所、同じ名前が1つだけ、の順にまとめる先を選ぶ
            var targets = same.filter { areas.contains(out[$0].stop.area ?? "") }
            if targets.isEmpty { targets = same.filter { out[$0].stop.area == nil } }
            if targets.isEmpty && same.count == 1 { targets = same }
            if targets.isEmpty {
                out.append(Entry(stop: StopRef(name: n, naviNames: [c.rawValue: n]), reading: Reading.of(n), initial: nil))
                byName[n, default: []].append(out.count - 1)
            } else {
                for i in targets {
                    var m = out[i].stop.naviNames ?? [:]
                    m[c.rawValue] = n
                    out[i].stop.naviNames = m
                }
            }
        }
    }

    private func splitArea(_ s: String) -> (String, String?) {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix(")"), let open = t.lastIndex(of: "(") {
            let base = String(t[..<open]).trimmingCharacters(in: .whitespaces)
            let area = String(t[t.index(after: open)..<t.index(before: t.endIndex)])
            return (base, area)
        }
        return (t, nil)
    }

    // MARK: - 探す（1文字目から）

    func search(_ raw: String, limit: Int = 60) -> [Entry] {
        let q = Reading.normalize(raw)
        let rawQ = raw.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var scored: [(Int, Entry)] = []
        for e in entries {
            let name = e.stop.name
            if !rawQ.isEmpty, name.hasPrefix(rawQ) { scored.append((3, e)); continue }
            var score = 0
            if name.hasPrefix(q) || e.reading.hasPrefix(q) { score = 3 }
            else if q.count == 1, e.initial == q { score = 2 }
            else if name.contains(q) || e.reading.contains(q) { score = 1 }
            if score > 0 { scored.append((score, e)) }
        }
        scored.sort { (a: (Int, Entry), b: (Int, Entry)) -> Bool in
            if a.0 != b.0 { return a.0 > b.0 }
            if a.1.reading != b.1.reading { return a.1.reading < b.1.reading }
            return a.1.stop.label < b.1.stop.label
        }
        var result: [Entry] = []
        for x in scored.prefix(limit) { result.append(x.1) }
        return result
    }
}

/// 読み（ひらがな）を作る・そろえる
enum Reading {
    static func of(_ s: String) -> String {
        let text = s as CFString
        let tok = CFStringTokenizerCreate(nil, text, CFRange(location: 0, length: (s as NSString).length),
                                          kCFStringTokenizerUnitWordBoundary, Locale(identifier: "ja") as CFLocale)
        var latin = ""
        while CFStringTokenizerAdvanceToNextToken(tok).rawValue != 0 {
            if let t = CFStringTokenizerCopyCurrentTokenAttribute(tok, kCFStringTokenizerAttributeLatinTranscription) as? String {
                latin += t
            }
        }
        let m = NSMutableString(string: latin)
        CFStringTransform(m, nil, kCFStringTransformLatinHiragana, false)
        return normalize(m as String)
    }

    /// カタカナをひらがなに、全角英数を半角に、空白をなくす
    static func normalize(_ s: String) -> String {
        let m = NSMutableString(string: ApproachParser.normalize(s))
        CFStringTransform(m, nil, kCFStringTransformHiraganaKatakana, true)
        return (m as String).filter { !$0.isWhitespace }.lowercased()
    }
}

/// 公式ページを見えないところで開き、停留所の名前を集める
@MainActor
final class StopListHarvester: NSObject, WKNavigationDelegate {
    struct KStop: Codable { var no: String; var name: String; var initial: String? }
    private var webView: WKWebView?
    private var loaded = false

    private func open(_ url: URL) async -> WKWebView? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.navigationDelegate = self
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first?.insertSubview(wv, at: 0)
        webView = wv
        wv.load(URLRequest(url: url, timeoutInterval: 20))
        for _ in 0..<80 {   // 最大20秒
            if loaded { return wv }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return loaded ? wv : nil
    }
    private func close() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    /// 神奈中: 50音の一覧ページの選択肢（停留所番号と名前）を全部読む
    func kanachu() async -> [KStop] {
        defer { close() }
        guard let url = URL(string: "https://real.kanachu.jp/pc/selectinitial?fromToType=1&fNO=&tNO="),
              let wv = await open(url) else { return [] }
        let js = #"""
        const out = {};
        const headOf = (el) => {
          for (let n = el, i = 0; n && i < 8; n = n.parentElement, i++) {
            const h = n.querySelector && n.querySelector('h2,h3');
            if (h) { const m = h.textContent.match(/「(.)」/); if (m) return m[1]; }
          }
          return '';
        };
        const grab = () => {
          document.querySelectorAll('option').forEach(o => {
            const t = (o.textContent || '').trim();
            const v = (o.value || '').trim();
            if (!t) return;
            const key = v + '|' + t;
            if (!out[key]) out[key] = [v, t, headOf(o)];
          });
        };
        grab();
        const links = [...document.querySelectorAll('a')].filter(a => /^[ぁ-ゖ]$/.test((a.textContent || '').trim()));
        for (const a of links) {
          const ini = a.textContent.trim();
          a.click();
          for (let i = 0; i < 20; i++) {
            await new Promise(r => setTimeout(r, 150));
            if ([...document.querySelectorAll('h2,h3')].some(h => h.textContent.includes('「' + ini + '」'))) break;
          }
          await new Promise(r => setTimeout(r, 200));
          grab();
          Object.values(out).forEach(x => { if (!x[2]) x[2] = ''; });
        }
        return JSON.stringify(Object.values(out));
        """#
        guard let r = try? await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page),
              let s = r as? String, let data = s.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String]] else { return [] }
        var out: [KStop] = []
        for row in rows where row.count >= 2 {
            // 選択肢の値から停留所番号（数字）を取り出す
            guard let no = ApproachParser.first(#"(\d{4,6})"#, in: row[0]) else { continue }
            out.append(KStop(no: no, name: ApproachParser.normalize(row[1]),
                             initial: row.count > 2 && !row[2].isEmpty ? row[2] : nil))
        }
        return out
    }

    /// バスナビ（江ノ電・相鉄・小田急）: 停留所の入力欄に「あ」「い」…と入れて、出てくる候補を全部集める
    func navi(host: String) async -> [String] {
        defer { close() }
        guard let url = URL(string: "https://\(host)/wgsys/wgs/search.htm?locale=ja"),
              let wv = await open(url) else { return [] }
        let js = #"""
        const kana = 'あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわがぎぐげござじずぜぞだぢづでどばびぶべぼぱぴぷぺぽ'.split('');
        const inp = [...document.querySelectorAll('input[type=text],input:not([type])')].find(i => i.offsetParent !== null) || document.querySelector('input');
        if (!inp) return '[]';
        const names = new Set();
        const $ = window.jQuery;
        for (const k of kana) {
          inp.focus();
          inp.value = k;
          if ($ && $(inp).autocomplete) { try { $(inp).autocomplete('search', k); } catch (e) {} }
          inp.dispatchEvent(new Event('input', { bubbles: true }));
          inp.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, key: k }));
          inp.dispatchEvent(new KeyboardEvent('keyup', { bubbles: true, key: k }));
          let last = -1;
          for (let i = 0; i < 20; i++) {
            await new Promise(r => setTimeout(r, 150));
            const n = document.querySelectorAll('ul.ui-autocomplete li').length;
            if (n > 0 && n === last) break;
            last = n;
          }
          document.querySelectorAll('ul.ui-autocomplete li').forEach(li => {
            const t = (li.textContent || '').trim();
            if (t && t !== '現在地') names.add(t);
          });
        }
        return JSON.stringify([...names]);
        """#
        guard let r = try? await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page),
              let s = r as? String, let data = s.data(using: .utf8),
              let names = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return names
    }
}
