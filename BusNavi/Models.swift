import Foundation
import CoreLocation

/// バス会社
enum Company: String, Codable, CaseIterable, Identifiable {
    case kanachu, enoden, sotetsu, odakyu
    var id: String { rawValue }
    var label: String {
        switch self {
        case .kanachu: return "神奈中"
        case .enoden: return "江ノ電"
        case .sotetsu: return "相鉄"
        case .odakyu: return "小田急"
        }
    }
    /// 江ノ電・相鉄・小田急は同じしくみ（バスナビ）。そのホスト名
    var naviHost: String? {
        switch self {
        case .kanachu: return nil
        case .enoden: return "enoden-bus.bus-navigation.jp"
        case .sotetsu: return "sotetsu-bus.bus-navigation.jp"
        case .odakyu: return "odakyu.bus-navigation.jp"
        }
    }
    /// バスナビの会社（江ノ電以外）
    static let otherNavi: [Company] = [.sotetsu, .odakyu]
}

/// 停留所。会社ごとの呼び方を持つ（片方の会社だけのこともある）
struct StopRef: Codable, Hashable, Identifiable {
    var name: String          // 画面に出す名前（市区名なし）
    var area: String?         // 市区名（神奈中の一覧にあるとき）
    var kanachuNo: String?    // 神奈中バスロケの停留所番号
    var enodenName: String?   // 江ノ電バスナビでの停留所名
    var naviNames: [String: String]?   // 相鉄・小田急のバスナビでの停留所名（会社 → 名前）
    var routes: [String: [String]]?    // そこを通る系統（会社 → 系統）。国土数値情報のデータから
    var lat: Double?          // 地図で見つけたときの位置（目的地検索で使う）
    var lng: Double?
    var id: String {
        let others = (naviNames ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        return "\(name)|\(area ?? "")|\(kanachuNo ?? "")|\(enodenName ?? "")|\(others)"
    }

    init(name: String, area: String? = nil, kanachuNo: String? = nil, enodenName: String? = nil,
         naviNames: [String: String]? = nil, lat: Double? = nil, lng: Double? = nil) {
        self.name = name; self.area = area; self.kanachuNo = kanachuNo; self.enodenName = enodenName
        self.naviNames = naviNames; self.lat = lat; self.lng = lng
    }

    /// その会社でこの停留所を通る系統（データがなければ nil）
    func routes(_ c: Company) -> Set<String>? {
        routes?[c.rawValue].map { Set($0.map(BusData.routeKey)) }
    }

    /// その会社のバスナビでの名前
    func naviName(_ c: Company) -> String? {
        c == .enoden ? enodenName : naviNames?[c.rawValue]
    }

    var companies: [Company] {
        var c: [Company] = []
        if kanachuNo != nil { c.append(.kanachu) }
        if enodenName != nil { c.append(.enoden) }
        for o in Company.otherNavi where naviNames?[o.rawValue] != nil { c.append(o) }
        return c
    }
    var label: String { area.map { "\(name)（\($0)）" } ?? name }
    var coordinate: CLLocationCoordinate2D? {
        guard let lat, let lng else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }
    // 位置は同じ停留所かどうかに関係しない
    static func == (a: StopRef, b: StopRef) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// 0.5までの保存データ（名前だけ）を読み替えるための停留所
enum StopCatalog {
    static let all: [StopRef] = [
        StopRef(name: "鍛冶ヶ谷", area: "横浜市栄区", kanachuNo: "11064", enodenName: "鍛冶ヶ谷"),
        StopRef(name: "本郷石橋", area: "横浜市栄区", kanachuNo: "11063", enodenName: "本郷石橋"),
        StopRef(name: "天神橋", area: "横浜市栄区", kanachuNo: "11008", enodenName: "天神橋"),
        StopRef(name: "南河内", area: "横浜市栄区", kanachuNo: "11009", enodenName: nil),
        StopRef(name: "大船駅", area: "横浜市栄区", kanachuNo: "11218", enodenName: "大船駅東口"),
    ]
    static func stop(_ name: String) -> StopRef? { all.first { $0.name == name } }
}

/// 登録した「乗る停留所 → 降りる停留所」
struct Trip: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: StopRef
    var goal: StopRef
    var destination: String?   // 目的地から探したときの目的地の名前
    var walkMinutes: Int?      // 降りてから目的地まで歩く時間

    init(id: UUID = UUID(), start: StopRef, goal: StopRef, destination: String? = nil, walkMinutes: Int? = nil) {
        self.id = id; self.start = start; self.goal = goal
        self.destination = destination; self.walkMinutes = walkMinutes
    }

    // 0.5までは from/to に名前だけを入れていたので、読み替える
    private enum Keys: String, CodingKey { case id, start, goal, from, to, destination, walkMinutes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        destination = try? c.decodeIfPresent(String.self, forKey: .destination)
        walkMinutes = try? c.decodeIfPresent(Int.self, forKey: .walkMinutes)
        if let s = try? c.decode(StopRef.self, forKey: .start), let g = try? c.decode(StopRef.self, forKey: .goal) {
            start = s; goal = g
        } else {
            let f = try c.decode(String.self, forKey: .from)
            let t = try c.decode(String.self, forKey: .to)
            start = StopCatalog.stop(f) ?? StopRef(name: f)
            goal = StopCatalog.stop(t) ?? StopRef(name: t)
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(start, forKey: .start)
        try c.encode(goal, forKey: .goal)
        try c.encodeIfPresent(destination, forKey: .destination)
        try c.encodeIfPresent(walkMinutes, forKey: .walkMinutes)
    }

    var from: String { start.name }
    var to: String { goal.name }
    var title: String { "\(from) → \(to)" }
    var reversed: Trip { Trip(start: goal, goal: start) }

    /// 両方の停留所を走っている会社
    var companies: [Company] {
        Company.allCases.filter { start.companies.contains($0) && goal.companies.contains($0) }
    }

    /// その会社の公式の接近情報ページ（画面には出さず、裏で読むだけ）
    func url(for company: Company) -> URL? {
        switch company {
        case .kanachu:
            guard let a = start.kanachuNo, let b = goal.kanachuNo else { return nil }
            return URL(string: "https://real.kanachu.jp/pc/displayapproachinfo?fNO=\(a)&tNO=\(b)")
        case .enoden, .sotetsu, .odakyu:
            guard let host = company.naviHost, let a = start.naviName(company), let b = goal.naviName(company) else { return nil }
            var c = URLComponents(string: "https://\(host)/wgsys/wgs/bus.htm")!
            c.queryItems = [
                .init(name: "tabName", value: "searchTab"),
                .init(name: "from", value: a), .init(name: "fromType", value: "1"),
                .init(name: "to", value: b), .init(name: "toType", value: "1"),
                .init(name: "locale", value: "ja"), .init(name: "bsid", value: "1"),
                .init(name: "mapFlag", value: "false"), .init(name: "existYn", value: "N"),
            ]
            return c.url
        }
    }

    static let defaults: [Trip] = []
}

/// バス1台ぶんの情報
struct Approach: Identifiable, Hashable, Codable {
    var id = UUID()
    var company: Company
    var tripID: UUID
    var from: String
    var to: String
    var route: String?         // 系統（例: 船20）
    var destination: String?   // 行き先
    var departAt: Date?        // 乗る停留所に来る（出る）見込み時刻
    var arriveAt: Date?        // 降りる停留所に着く見込み時刻
    var minutes: Int?          // あと何分
    var soon: Bool = false     // まもなく
    var delayMinutes: Int?     // 遅れ
    var note: String?          // 「△△駅を12:00発予定」など
    // 今どこにいるか
    var position: String?      // 今いる（直前に出た）停留所の名前。分かるときだけ
    var stopsAway: Int?        // 乗る停留所まであといくつ前か
    var waitingAt: String?     // まだ始発を出ていないときの始発の停留所（分かれば）
    var notDeparted: Bool?     // 始発を出る前
    var nearStops: [String]?   // 乗る停留所の手前の停留所（神奈中）。最後が乗る停留所
    var routeLink: String?     // そのバスの通る停留所の一覧のページ（神奈中の「バスルートを表示」）

    /// 今から見て、あと何分か（時刻が分かっていれば時刻から計算し直す）
    func minutesLeft(now: Date = Date()) -> Int? {
        if let d = departAt { return max(0, Int((d.timeIntervalSince(now) / 60).rounded(.up))) }
        return minutes
    }
}
