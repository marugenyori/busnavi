import Foundation
import CoreLocation
import MapKit

/// 国土数値情報（国土交通省）のバス停留所（P11）とバスルート（N07）、2022年度のデータ（CC BY 4.0）。
/// 停留所の位置と、そこを通る系統、各社の路線の道の形を持つ。
/// 行き方は「同じ会社の同じ系統が、乗る停留所と降りる停留所の両方を通るか」で計算する。
struct DataStop: Hashable {
    let name: String
    let company: Company
    let lat: Double
    let lng: Double
    let routes: Set<String>
    var coord: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lng) }
    var location: CLLocation { CLLocation(latitude: lat, longitude: lng) }
}

@MainActor
final class BusData {
    static let shared = BusData()
    static let credit = "停留所と路線: 国土数値情報（国土交通省）2022年度をもとに作成"

    private(set) var stops: [DataStop] = []
    private var byKey: [String: [Int]] = [:]   // 名前（そろえたもの） → stops の番号

    private init() {
        guard let url = Bundle.main.url(forResource: "stops", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            writeLog("データ", "停留所のデータを読めませんでした")
            return
        }
        for r in raw {
            guard let n = r["n"] as? String, let o = r["o"] as? String, let c = Company(rawValue: o),
                  let la = r["la"] as? Double, let lo = r["lo"] as? Double else { continue }
            let s = DataStop(name: n, company: c, lat: la, lng: lo, routes: Set((r["r"] as? [String]) ?? []))
            byKey[Self.key(n), default: []].append(stops.count)
            stops.append(s)
        }
        writeLog("データ", "停留所 \(stops.count)件を読みました")
    }

    nonisolated static func key(_ s: String) -> String { ApproachParser.nameKey(RouteModel.cleanStopName(s)) }

    /// 系統の名前をそろえる（「船０５」→「船05」）
    nonisolated static func routeKey(_ s: String) -> String { ApproachParser.nameKey(s) }

    /// ある場所のまわりの停留所（近い順）
    func near(_ c: CLLocationCoordinate2D, radius: Double, companies: Set<Company>? = nil) -> [(stop: DataStop, meters: Double)] {
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        // まず緯度経度の範囲でしぼる
        let dLat = radius / 111_000, dLng = radius / 91_000
        var out: [(DataStop, Double)] = []
        for s in stops where abs(s.lat - c.latitude) < dLat && abs(s.lng - c.longitude) < dLng {
            if let cs = companies, !cs.contains(s.company) { continue }
            let m = s.location.distance(from: here)
            if m <= radius { out.append((s, m)) }
        }
        return out.sorted { $0.1 < $1.1 }
    }

    /// 名前の合う停留所（会社をしぼれる）
    func named(_ name: String, company: Company? = nil) -> [DataStop] {
        (byKey[Self.key(name)] ?? []).map { stops[$0] }.filter { company == nil || $0.company == company }
    }

    // MARK: - 会社のサイトでの呼び方（神奈中は停留所の番号、バスナビは名前）

    private var wardCache: [String: String] = [:]

    /// 位置から住所（市区町村）を調べる
    private func address(of s: DataStop) async -> String {
        let k = "\(s.lat),\(s.lng)"
        if let a = wardCache[k] { return a }
        let pm = try? await CLGeocoder().reverseGeocodeLocation(s.location, preferredLocale: Locale(identifier: "ja_JP")).first
        let a = [pm?.administrativeArea, pm?.subAdministrativeArea, pm?.locality, pm?.subLocality].compactMap { $0 }.joined()
        wardCache[k] = a
        return a
    }

    /// データの停留所を、会社のサイトで使う停留所に結び付ける。結び付けられないときは nil（間違えるよりは出さない）
    func siteStop(_ s: DataStop, directory: StopDirectory) async -> StopRef? {
        let k = Self.key(s.name)
        switch s.company {
        case .kanachu:
            let cands = directory.entries.filter { $0.stop.kanachuNo != nil && Self.key($0.stop.name) == k }
            if cands.count == 1 { return withData(cands[0].stop, s) }
            if cands.isEmpty {
                writeLog("データ", "神奈中の一覧に \(s.name) がありません")
                return nil
            }
            // 同じ名前がいくつもある: 停留所の位置の住所と、一覧の市区を比べる
            let addr = await address(of: s)
            let hit = cands.filter { e in e.stop.area.map { addr.contains(RouteModel.wardKey($0)) } ?? false }
            if hit.count == 1 { return withData(hit[0].stop, s) }
            writeLog("データ", "神奈中の \(s.name) が\(cands.count)つあり、どれか決められません（住所: \(addr)）")
            return nil
        case .enoden, .sotetsu, .odakyu:
            // 一覧（サイトの候補）に同じ名前があればその書き方で。なければデータの名前のまま
            let site = directory.entries.compactMap { $0.stop.naviName(s.company) }.first { Self.key($0) == k } ?? s.name
            var ref = StopRef(name: s.name, lat: s.lat, lng: s.lng)
            if s.company == .enoden { ref.enodenName = site } else { ref.naviNames = [s.company.rawValue: site] }
            ref.routes = [s.company.rawValue: s.routes.sorted()]
            return ref
        }
    }

    /// 一覧から選んだ停留所に、データの位置と系統を付ける（同じ名前がいくつもあれば、市区で決める）
    func locate(_ ref: StopRef) async -> StopRef {
        var r = ref
        var cands = named(ref.name).filter { ref.companies.contains($0.company) }
        if cands.isEmpty { cands = named(ref.name) }
        // 150m以内のものは同じ停留所（道の反対側など）
        var groups: [[DataStop]] = []
        for c in cands {
            if let i = groups.firstIndex(where: { $0[0].location.distance(from: c.location) < 150 }) { groups[i].append(c) } else { groups.append([c]) }
        }
        var pick: [DataStop]?
        if groups.count == 1 {
            pick = groups[0]
        } else if let area = ref.area {
            var hits: [[DataStop]] = []
            let ward = RouteModel.wardKey(area)
            for g in groups {
                let addr = await address(of: g[0])
                if addr.contains(ward) { hits.append(g) }
            }
            if hits.count == 1 { pick = hits[0] }
        }
        guard let g = pick else {
            writeLog("データ", "\(ref.name) の位置を1つに決められません（候補\(groups.count)か所）")
            return r
        }
        r.lat = g[0].lat
        r.lng = g[0].lng
        var routes: [String: [String]] = [:]
        for d in g { routes[d.company.rawValue, default: []] += d.routes.sorted() }
        r.routes = routes
        return r
    }

    private func withData(_ ref: StopRef, _ s: DataStop) -> StopRef {
        // 神奈中の番号だけを持つ停留所にする（他社の名前は、他社のデータの停留所から別に付ける）
        var r = StopRef(name: ref.name, area: ref.area, kanachuNo: ref.kanachuNo, lat: s.lat, lng: s.lng)
        r.routes = [Company.kanachu.rawValue: s.routes.sorted()]
        return r
    }

    /// 同じ場所（150m以内）・同じ名前の各社の停留所を、1つの StopRef にまとめる
    static func merge(_ refs: [StopRef]) -> [StopRef] {
        var out: [StopRef] = []
        for r in refs {
            if let i = out.firstIndex(where: { o in
                key(o.name) == key(r.name) && (o.coordinate.flatMap { a in r.coordinate.map { b in
                    CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) < 150 } } ?? false)
            }) {
                var m = out[i]
                if m.kanachuNo == nil, let k = r.kanachuNo { m.kanachuNo = k; m.area = r.area }
                if m.enodenName == nil, let e = r.enodenName { m.enodenName = e }
                if let n = r.naviNames { m.naviNames = (m.naviNames ?? [:]).merging(n) { a, _ in a } }
                if let rs = r.routes { m.routes = (m.routes ?? [:]).merging(rs) { a, _ in a } }
                out[i] = m
            } else {
                out.append(r)
            }
        }
        return out
    }

    // MARK: - 路線の道の形

    private var graphs: [Company: RoadGraph] = [:]

    func graph(_ c: Company) -> RoadGraph? {
        if let g = graphs[c] { return g }
        guard let url = Bundle.main.url(forResource: "routes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: [[[Double]]]],
              let lines = all[c.rawValue] else { return nil }
        let g = RoadGraph(lines: lines)
        graphs[c] = g
        writeLog("データ", "\(c.label)の路線の道: \(lines.count)本・点\(g.pointCount)")
        return g
    }
}

/// 路線の道をつないだ網。停留所から停留所まで、道に沿った線を探す
final class RoadGraph {
    private var points: [CLLocationCoordinate2D] = []
    private var index: [String: Int] = [:]
    private var edges: [[(to: Int, m: Double)]] = []
    var pointCount: Int { points.count }

    init(lines: [[[Double]]]) {
        for line in lines {
            var prev: Int?
            for p in line where p.count >= 2 {
                let id = node(p[0], p[1])
                if let a = prev, a != id {
                    let m = Self.dist(points[a], points[id])
                    edges[a].append((id, m))
                    edges[id].append((a, m))
                }
                prev = id
            }
        }
    }

    private func node(_ lat: Double, _ lng: Double) -> Int {
        // 1mほどの差は同じ点とみなす（線どうしがつながるように）
        let k = "\(Int((lat * 100_000).rounded())),\(Int((lng * 100_000).rounded()))"
        if let i = index[k] { return i }
        points.append(CLLocationCoordinate2D(latitude: lat, longitude: lng))
        edges.append([])
        index[k] = points.count - 1
        return points.count - 1
    }

    static func dist(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    /// いちばん近い道の点（maxMeters以内）
    private func nearest(_ c: CLLocationCoordinate2D, maxMeters: Double) -> Int? {
        var best: (Int, Double)?
        let dLat = maxMeters / 111_000, dLng = maxMeters / 91_000
        for (i, p) in points.enumerated() where abs(p.latitude - c.latitude) < dLat && abs(p.longitude - c.longitude) < dLng {
            let m = Self.dist(p, c)
            if m <= maxMeters, best == nil || m < best!.1 { best = (i, m) }
        }
        return best?.0
    }

    /// 2つの停留所の間の、道に沿った線。見つからないか遠回りすぎるときは nil
    func path(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> [CLLocationCoordinate2D]? {
        guard let s = nearest(a, maxMeters: 120), let t = nearest(b, maxMeters: 120) else { return nil }
        if s == t { return [a, b] }
        let straight = Self.dist(a, b)
        let limit = max(1500, straight * 3)
        // ダイクストラ（遠回りしすぎる所は探さない）
        var dist: [Int: Double] = [s: 0]
        var prev: [Int: Int] = [:]
        var heap = MinHeap()
        heap.push(0, s)
        var done = Set<Int>()
        while let (du, u) = heap.pop() {
            if done.contains(u) { continue }
            if u == t { break }
            done.insert(u)
            if du > limit || done.count > 30_000 { return nil }
            for e in edges[u] where !done.contains(e.to) {
                let nd = du + e.m
                if nd < (dist[e.to] ?? .infinity) {
                    dist[e.to] = nd
                    prev[e.to] = u
                    heap.push(nd, e.to)
                }
            }
        }
        guard dist[t] != nil else { return nil }
        var path: [CLLocationCoordinate2D] = [b]
        var cur = t
        while cur != s {
            path.append(points[cur])
            guard let p = prev[cur] else { return nil }
            cur = p
        }
        path.append(points[s])
        path.append(a)
        return path.reversed()
    }
}

/// 小さい順に取り出せる山（ダイクストラ用）
struct MinHeap {
    private var a: [(Double, Int)] = []
    mutating func push(_ k: Double, _ v: Int) {
        a.append((k, v))
        var i = a.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if a[p].0 <= a[i].0 { break }
            a.swapAt(p, i); i = p
        }
    }
    mutating func pop() -> (Double, Int)? {
        guard !a.isEmpty else { return nil }
        let top = a[0]
        let last = a.removeLast()
        if !a.isEmpty {
            a[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < a.count && a[l].0 < a[m].0 { m = l }
                if r < a.count && a[r].0 < a[m].0 { m = r }
                if m == i { break }
                a.swapAt(m, i); i = m
            }
        }
        return top
    }
}
