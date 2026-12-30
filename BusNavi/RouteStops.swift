import Foundation
import MapKit

/// バスが通る停留所の順番を会社のサイトから取り、地図の位置を探す
@MainActor
enum RouteStops {

    /// 乗る停留所から降りる停留所までに通る停留所の名前（両端を含む）
    static func names(for bus: Approach, trip: Trip) async -> [String] {
        var list: [String] = []
        switch bus.company {
        case .kanachu:
            list = await kanachu(bus)
        case .enoden, .sotetsu, .odakyu:
            list = await navi(trip: trip, company: bus.company)
            // バスナビの詳細は途中の停留所だけなので、両端を足す
            if !list.isEmpty { list = [trip.from] + list + [trip.to] }
        }
        let sliced = slice(list, from: trip.from, to: trip.to, company: bus.company, trip: trip)
        writeLog("路線", "\(bus.company.label) \(bus.route ?? ""): 通る停留所 \(sliced.count)か所 \(sliced.joined(separator: "→"))")
        return sliced
    }

    /// 神奈中: 「バスルートを表示」のページに、その系統の停留所が順に並んでいる
    private static func kanachu(_ bus: Approach) async -> [String] {
        guard let link = bus.routeLink, let url = URL(string: link),
              let r = try? await HTMLText.fetch(url) else { return [] }
        let text = ApproachParser.normalize(r.text)
        guard let s = text.range(of: "のバスルートです。") else { return [] }
        var body = String(text[s.upperBound...])
        if let e = body.range(of: "前のページへ戻る") { body = String(body[..<e.lowerBound]) }
        return body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                guard !line.isEmpty, line.count <= 20, !line.contains("自動更新") else { return false }
                // 「よ92」のような車両番号は外す
                return line.range(of: #"^[ぁ-んァ-ン]{1,2}\s?\d+\s*[※★T]?$"#, options: .regularExpression) == nil
            }
    }

    /// バスナビ（江ノ電・相鉄・小田急）: 乗り換えなしのバスの「詳細」を開き、途中の停留所の一覧を読む
    private static func navi(trip: Trip, company: Company) async -> [String] {
        guard let url = trip.url(for: company) else { return [] }
        let js = #"""
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const tables = [...document.querySelectorAll('table')].filter(t => /乗り換え[：:]\s*なし/.test(t.innerText));
        if (!tables.length) return '[]';
        const det = [...tables[0].querySelectorAll('*')].find(e => e.children.length === 0 && e.textContent.trim() === '詳細');
        if (!det) return '[]';
        det.click();
        for (let i = 0; i < 20; i++) { await sleep(200); if (document.body.innerText.includes('乗車区間')) break; }
        // 途中の停留所を開くボタン（「系統」の欄の近くにある # のリンク）
        const box = [...document.querySelectorAll('*')].find(e => e.children.length > 0 && /系統\s*:/.test(e.textContent) && e.querySelector('a[href="#"]'));
        const more = box ? box.querySelector('a[href="#"]') : null;
        if (more) more.click();
        for (let i = 0; i < 20; i++) {
          await sleep(200);
          const rows = [...document.querySelectorAll('tr')].filter(tr => tr.cells.length === 2 && /^\d{1,2}:\d{2}$/.test(tr.cells[1].innerText.trim()));
          if (rows.length) return JSON.stringify(rows.map(tr => tr.cells[0].innerText.trim()));
        }
        return '[]';
        """#
        guard let r = await PageTextFetcher().run(url, markers: ApproachParser.enodenMarkers, js: js) as? String,
              let data = r.data(using: .utf8),
              let names = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return names
    }

    /// 乗る停留所から降りる停留所までを切り出す
    private static func slice(_ list: [String], from: String, to: String, company: Company, trip: Trip) -> [String] {
        let key = { (s: String) in ApproachParser.nameKey(s) }
        let fromKeys = [from, trip.start.naviName(company) ?? from].map(key)
        let toKeys = [to, trip.goal.naviName(company) ?? to].map(key)
        guard let i = list.firstIndex(where: { n in fromKeys.contains { key(n).hasPrefix($0) || $0.hasPrefix(key(n)) } }) else { return [] }
        guard let j = list[i...].firstIndex(where: { n in toKeys.contains { key(n).hasPrefix($0) || $0.hasPrefix(key(n)) } }), j > i else { return [] }
        return Array(list[i...j])
    }

    // MARK: - 位置

    private static var cache: [String: CLLocationCoordinate2D] = [:]

    /// 停留所の名前を、地図で順に探す（前の停留所の近くにあるものを選ぶ）
    static func locate(_ names: [String], first: CLLocationCoordinate2D?, last: CLLocationCoordinate2D?) async -> [(name: String, coord: CLLocationCoordinate2D)] {
        guard names.count > 2, var prev = first else { return [] }
        var out: [(String, CLLocationCoordinate2D)] = []
        for (i, n) in names.enumerated() {
            if i == 0, let f = first { out.append((n, f)); continue }
            if i == names.count - 1, let l = last { out.append((n, l)); continue }
            if let c = cache[n] {
                out.append((n, c)); prev = c; continue
            }
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = "\(n) バス停"
            req.region = MKCoordinateRegion(center: prev, latitudinalMeters: 4000, longitudinalMeters: 4000)
            req.resultTypes = .pointOfInterest
            let items = (try? await MKLocalSearch(request: req).start().mapItems) ?? []
            let here = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
            let want = RouteModel.cleanStopName(n)
            // 名前が合うもののうち、前の停留所にいちばん近いもの（2km以内）
            let named = items.filter { RouteModel.cleanStopName($0.name ?? "").hasPrefix(want) }
            let best = named.min {
                CLLocation(latitude: $0.placemark.coordinate.latitude, longitude: $0.placemark.coordinate.longitude).distance(from: here)
                    < CLLocation(latitude: $1.placemark.coordinate.latitude, longitude: $1.placemark.coordinate.longitude).distance(from: here)
            }
            if let b = best {
                let c = b.placemark.coordinate
                if CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: here) < 2000 {
                    cache[n] = c
                    out.append((n, c))
                    prev = c
                }
            }
        }
        writeLog("路線", "地図で位置が分かった停留所: \(out.count)/\(names.count)")
        return out
    }
}
