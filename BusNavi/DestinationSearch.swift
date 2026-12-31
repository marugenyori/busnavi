import SwiftUI
import MapKit
import CoreLocation

// MARK: - 出発地・目的地

/// 出発地や目的地に選べるもの: 現在地、地図の場所（店・施設・住所）、バス停
struct RoutePoint: Equatable {
    enum Kind: Equatable { case here, place, stop }
    var kind: Kind
    var title: String
    var coordinate: CLLocationCoordinate2D?
    var stop: StopRef?

    static func == (a: RoutePoint, b: RoutePoint) -> Bool {
        a.kind == b.kind && a.title == b.title && a.stop == b.stop
            && a.coordinate?.latitude == b.coordinate?.latitude && a.coordinate?.longitude == b.coordinate?.longitude
    }
    var icon: String {
        switch kind {
        case .here: return "location.fill"
        case .place: return "mappin.circle.fill"
        case .stop: return "bus.fill"
        }
    }
}

/// 探す画面を開いたときに、どちらの欄を入力するか
enum RouteFocus { case origin, dest }

/// 歩いて行ける停留所
struct NearStop: Identifiable, Hashable {
    var stop: StopRef
    var walkMinutes: Int      // 歩く時間（バス停そのものを選んだときは0）
    var meters: Double
    var estimated: Bool       // 地図の徒歩ルートが取れず、直線の距離から見積もった
    var id: String { stop.id }
}

/// 地図の場所の候補（打つたびに出す）
@MainActor
final class PlaceCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var completions: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
        // 神奈川あたりを優先
        completer.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 35.37, longitude: 139.53),
                                              latitudinalMeters: 60_000, longitudinalMeters: 60_000)
    }
    func type(_ q: String) {
        if q.isEmpty { completions = []; return }
        completer.queryFragment = q
    }
    nonisolated func completerDidUpdateResults(_ c: MKLocalSearchCompleter) {
        let r = c.results
        Task { @MainActor in self.completions = Array(r.prefix(6)) }
    }
    nonisolated func completer(_ c: MKLocalSearchCompleter, didFailWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor in writeLog("地図", "候補の取得に失敗: \(msg)") }
    }
    func resolve(_ c: MKLocalSearchCompletion) async -> MKMapItem? {
        do {
            return try await MKLocalSearch(request: MKLocalSearch.Request(completion: c)).start().mapItems.first
        } catch {
            writeLog("地図", "場所の取得に失敗: \(c.title) \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - 探す

@MainActor
final class RouteModel: ObservableObject {
    struct Plan: Identifiable {
        let id = UUID()
        var board: NearStop
        var alight: NearStop
        var bus: Approach?          // 歩いて間に合う、いちばん早いバス
        var arriveAt: Date?         // 目的地に着く見込み
        var status: [Company: String] = [:]
        var hasBus: Bool { bus != nil }
    }

    static let walkLimit = 15           // 歩いて何分までの停留所を候補にするか

    @Published var boardStops: [NearStop] = []
    @Published var alightStops: [NearStop] = []
    @Published var plans: [Plan] = []
    @Published var working = false
    @Published var note: String?
    @Published var progress: (done: Int, total: Int) = (0, 0)
    @Published var farthest: Plan?          // 直通がないとき、バスでいちばん目的地に近づける行き方
    @Published var farthestMeters: Double?  // そこから目的地までの直線距離
    @Published var lookingFarther = false

    /// 場所のまわりで、歩いて15分以内の停留所
    static func walkable(from p: RoutePoint, toStops: Bool, directory: StopDirectory) async -> [NearStop] {
        if p.kind == .stop, let s = p.stop { return [NearStop(stop: s, walkMinutes: 0, meters: 0, estimated: false)] }
        guard let c = p.coordinate else { return [] }
        // 15分で歩けるのはおよそ1.2km。道は曲がるので、直線では1.1kmまで探す
        let found = await nearbyStops(c, radius: 1100, limit: 14, directory: directory)
        writeLog("探す", "\(p.title) のまわりの停留所: \(found.count)件 \(found.map { "\($0.stop.name)(\(Int($0.meters))m)" }.joined(separator: ", "))")
        let here = MKMapItem(placemark: MKPlacemark(coordinate: c))
        var out: [NearStop] = []
        await withTaskGroup(of: NearStop?.self) { group in
            for f in found {
                group.addTask { @MainActor in
                    let stopItem = MKMapItem(placemark: MKPlacemark(coordinate: f.stop.coordinate ?? c))
                    let req = MKDirections.Request()
                    req.source = toStops ? here : stopItem
                    req.destination = toStops ? stopItem : here
                    req.transportType = .walking
                    if let r = try? await MKDirections(request: req).calculateETA() {
                        let m = Int((r.expectedTravelTime / 60).rounded(.up))
                        return NearStop(stop: f.stop, walkMinutes: m, meters: r.distance, estimated: false)
                    }
                    // 取れなければ、直線の1.3倍を分速80mで歩くとして見積もる
                    let m = Int((f.meters * 1.3 / 80).rounded(.up))
                    return NearStop(stop: f.stop, walkMinutes: m, meters: f.meters * 1.3, estimated: true)
                }
            }
            for await n in group { if let n { out.append(n) } }
        }
        out = out.filter { $0.walkMinutes <= walkLimit }.sorted { $0.walkMinutes < $1.walkMinutes }
        // 同じ名前・同じ会社の停留所が2つ出ることがあるので、近いほうだけ残す
        var seenNames = Set<String>()
        out = out.filter { n in
            let k = n.stop.name + "|" + n.stop.companies.map(\.rawValue).joined()
            return seenNames.insert(k).inserted
        }
        writeLog("探す", "歩いて\(walkLimit)分以内: \(out.map { "\($0.stop.name) \($0.walkMinutes)分" }.joined(separator: ", "))")
        return out
    }

    func loadStops(origin: RoutePoint?, dest: RoutePoint?, directory: StopDirectory) async {
        if let origin { boardStops = await Self.walkable(from: origin, toStops: true, directory: directory) } else { boardStops = [] }
        if let dest { alightStops = await Self.walkable(from: dest, toStops: false, directory: directory) } else { alightStops = [] }
    }

    /// 乗る候補 × 降りる候補 の直通の便を2社で確かめる
    func search(origin: RoutePoint, dest: RoutePoint, pickedBoard: NearStop?, pickedAlight: NearStop?, directory: StopDirectory) async {
        working = true
        note = nil
        plans = []
        farthest = nil
        farthestMeters = nil
        defer { working = false }
        let boards = pickedBoard.map { [$0] } ?? Array(boardStops.prefix(5))
        let alights = pickedAlight.map { [$0] } ?? Array(alightStops.prefix(5))
        if boards.isEmpty { note = "\(origin.title)から歩いて\(Self.walkLimit)分以内に、一覧にある停留所が見つかりませんでした"; return }
        if alights.isEmpty {
            note = "\(dest.title)まで歩いて\(Self.walkLimit)分以内に、一覧にある停留所が見つかりませんでした"
            await findFarthest(boards: boards, dest: dest, checked: [], directory: directory)
            return
        }

        var pairs: [(NearStop, NearStop)] = []
        for b in boards { for a in alights where b.stop != a.stop {
            // 同じ会社の同じ系統が、乗る停留所と降りる停留所の両方を通るものだけ（路線のデータで計算）
            let t = Trip(start: b.stop, goal: a.stop)
            if t.companies.contains(where: { Self.shares(b.stop, a.stop, $0) }) { pairs.append((b, a)) }
        } }
        writeLog("探す", "同じ系統が通る組み合わせ: \(pairs.map { "\($0.0.stop.name)→\($0.1.stop.name)" }.joined(separator: ", "))")
        if pairs.isEmpty {
            note = "歩いて行ける停留所どうしを、同じ系統のバスで結ぶ行き方はありません（乗り換えが要ります）"
            await findFarthest(boards: boards, dest: dest, checked: Set(alights.map(\.stop.id)), directory: directory)
            return
        }
        writeLog("探す", "\(origin.title) → \(dest.title): \(pairs.count)通りを調べます")
        progress = (0, pairs.count)
        let started = Date()

        // いっぺんに開きすぎないよう、4つずつ調べる
        var results: [Plan] = []
        var next = 0
        await withTaskGroup(of: Plan.self) { group in
            while next < min(4, pairs.count) {
                let (b, a) = pairs[next]
                group.addTask { @MainActor in await Self.check(board: b, alight: a) }
                next += 1
            }
            for await p in group {
                results.append(p)
                progress.done += 1
                plans = Self.sorted(results)
                if next < pairs.count {
                    let (b, a) = pairs[next]
                    group.addTask { @MainActor in await Self.check(board: b, alight: a) }
                    next += 1
                }
            }
        }
        writeLog("探す", String(format: "調べ終わり: %.1f秒、直通あり %d通り", Date().timeIntervalSince(started), results.filter(\.hasBus).count))
        if !results.contains(where: { $0.hasBus }) {
            note = "歩いて行ける停留所どうしを結ぶ直通のバスは、いま見つかりませんでした"
            await findFarthest(boards: boards, dest: dest, checked: Set(alights.map(\.stop.id)), directory: directory)
        }
    }

    /// 直通がないとき: 乗れる停留所から出るバスで、目的地にいちばん近づける停留所を探す
    private func findFarthest(boards: [NearStop], dest: RoutePoint, checked: Set<String>, directory: StopDirectory) async {
        guard let goal = dest.coordinate else {
            writeLog("探す", "目的地の位置が分からないので、近づける所は探せません")
            return
        }
        lookingFarther = true
        defer { lookingFarther = false }
        // 目的地に近い順に、4kmまでの停留所を候補にする
        let starts = Array(boards.prefix(3))
        // 目的地のまわり4kmの停留所のうち、乗る停留所と同じ系統が通るものだけ（路線のデータで計算）
        let around = await Self.nearbyStops(goal, radius: 4000, limit: 60, directory: directory)
            .filter { g in !checked.contains(g.stop.id) && starts.contains { b in
                Trip(start: b.stop, goal: g.stop).companies.contains { Self.shares(b.stop, g.stop, $0) } } }
        writeLog("探す", "近づける所を探します: 候補\(around.count)か所")
        var i = 0
        let batch = 6
        while i < around.count {
            let group = Array(around[i..<min(i + batch, around.count)])
            i += batch
            var pairs: [(NearStop, NearStop, Double)] = []
            for g in group {
                let alight = NearStop(stop: g.stop, walkMinutes: Int((g.meters * 1.3 / 80).rounded(.up)), meters: g.meters * 1.3, estimated: true)
                for b in starts where b.stop != g.stop && Trip(start: b.stop, goal: g.stop).companies.contains(where: { Self.shares(b.stop, g.stop, $0) }) {
                    pairs.append((b, alight, g.meters))
                }
            }
            if pairs.isEmpty { continue }
            progress = (0, pairs.count)
            var found: [(Plan, Double)] = []
            await withTaskGroup(of: (Plan, Double).self) { tg in
                for (b, a, m) in pairs {
                    tg.addTask { @MainActor in (await Self.check(board: b, alight: a), m) }
                }
                for await r in tg {
                    progress.done += 1
                    if r.0.hasBus { found.append(r) }
                }
            }
            if let best = found.min(by: { $0.1 < $1.1 }) {
                farthest = best.0
                farthestMeters = best.1
                writeLog("探す", "近づける所: \(best.0.alight.stop.name)（目的地まで直線\(Int(best.1))m）")
                return
            }
        }
        writeLog("探す", "4km以内に、直通で行ける停留所はありませんでした")
        note = "乗れる停留所からのバスでは、目的地の4km以内まで行けるものが、いま見つかりませんでした"
    }

    private static func check(board: NearStop, alight: NearStop) async -> Plan {
        let trip = Trip(start: board.stop, goal: alight.stop)
        var plan = Plan(board: board, alight: alight)
        var all: [Approach] = []
        for c in trip.companies {
            let r = await BoardModel.fetch(trip, c)
            if !r.found.isEmpty { plan.status[c] = "直通あり"; all += r.found }
            else if r.text == nil { plan.status[c] = "確かめられませんでした" }
            else { plan.status[c] = "直通なし" }
        }
        // 路線のデータで、両方の停留所を通る系統のバスだけにする（系統の名前が分かるとき）
        all = all.filter { a in
            guard let r = a.route, let shared = sharedRoutes(board.stop, alight.stop, a.company), !shared.isEmpty else { return true }
            if shared.contains(BusData.routeKey(r)) { return true }
            writeLog("探す", "系統が合わないので外す: \(a.company.label) \(r)（\(board.stop.name)→\(alight.stop.name) を通る系統: \(shared.sorted().joined(separator: ",")))")
            return false
        }
        // 停留所まで歩いて間に合うバスのうち、いちばん早いもの
        let catchable = all
            .filter { ($0.minutesLeft() ?? 0) >= board.walkMinutes }
            .sorted { ($0.minutesLeft() ?? 9999) < ($1.minutesLeft() ?? 9999) }
        // 乗る所と降りる所の距離に対して、バスの乗っている時間が短すぎるものは、停留所の取り違えなので外す
        let ok = catchable.filter { a in
            guard let s = board.stop.coordinate, let e = alight.stop.coordinate,
                  let d = a.departAt, let ar = a.arriveAt else { return true }
            let meters = CLLocation(latitude: s.latitude, longitude: s.longitude)
                .distance(from: CLLocation(latitude: e.latitude, longitude: e.longitude))
            let minutes = max(1, ar.timeIntervalSince(d) / 60)
            if meters > max(2000, minutes * 450) {
                writeLog("探す", "距離と時間が合わないので外す: \(board.stop.name)→\(alight.stop.name) 直線\(Int(meters))m を\(Int(minutes))分（\(a.route ?? "")）")
                return false
            }
            return true
        }
        plan.bus = ok.first
        if let b = plan.bus, let arr = b.arriveAt {
            plan.arriveAt = arr.addingTimeInterval(Double(alight.walkMinutes) * 60)
        }
        return plan
    }

    private static func sorted(_ ps: [Plan]) -> [Plan] {
        ps.sorted { (a: Plan, b: Plan) -> Bool in
            if a.hasBus != b.hasBus { return a.hasBus }
            let x = a.arriveAt ?? .distantFuture, y = b.arriveAt ?? .distantFuture
            if x != y { return x < y }
            return a.board.walkMinutes + a.alight.walkMinutes < b.board.walkMinutes + b.alight.walkMinutes
        }
    }

    /// 場所のまわりの、Appleの地図にあるバス停を集める（いくつかの探し方を合わせる）
    static func transitItems(_ center: CLLocationCoordinate2D, radius: Double) async -> [MKMapItem] {
        var items: [MKMapItem] = []
        // 1. 公共交通の場所を、範囲で探す
        let poi = MKLocalPointsOfInterestRequest(center: center, radius: min(radius, MKLocalPointsOfInterestRequest.maxRadius))
        poi.pointOfInterestFilter = MKPointOfInterestFilter(including: [.publicTransport])
        if let r = try? await MKLocalSearch(request: poi).start().mapItems { items += r }
        // 2. 「バス停」「バス」の言葉で探す（1で出てこないバス停が出ることがある）
        for q in ["バス停", "バス", "停留所"] {
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = q
            req.region = MKCoordinateRegion(center: center, latitudinalMeters: radius * 2, longitudinalMeters: radius * 2)
            req.resultTypes = .pointOfInterest
            if let r = try? await MKLocalSearch(request: req).start().mapItems { items += r }
        }
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        var seen = Set<String>()
        return items.filter { it in
            let c = it.placemark.coordinate
            let key = "\(it.name ?? "")|\(Int(c.latitude * 10000))|\(Int(c.longitude * 10000))"
            guard seen.insert(key).inserted else { return false }
            return CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: here) <= radius
        }
    }

    /// 場所のまわりの停留所。国土数値情報の停留所の位置から探し、会社のサイトの停留所に結び付ける
    static func nearbyStops(_ center: CLLocationCoordinate2D, radius: Double, limit: Int = 8, directory: StopDirectory)
        async -> [(stop: StopRef, meters: Double)] {
        await BusData.shared.ready()
        let data = BusData.shared.near(center, radius: radius)
        var seen = Set<String>()
        var refs: [StopRef] = []
        for (s, _) in data {
            // 同じ会社・同じ名前（道の反対側など）は近いほうだけ
            guard seen.insert("\(s.company.rawValue)|\(BusData.key(s.name))").inserted else { continue }
            if let r = await BusData.shared.siteStop(s, directory: directory) { refs.append(r) }
            if refs.count >= limit * 2 { break }
        }
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let out = BusData.merge(refs).compactMap { r -> (stop: StopRef, meters: Double)? in
            guard let c = r.coordinate else { return nil }
            return (r, CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: here))
        }
        .sorted { $0.meters < $1.meters }
        writeLog("データ", "まわり\(Int(radius))mの停留所: \(out.prefix(limit).map { "\($0.stop.name)[\($0.stop.companies.map(\.label).joined(separator: "・"))]" }.joined(separator: ", "))")
        return Array(out.prefix(limit))
    }

    /// 2つの停留所を、同じ会社の同じ系統が通るか（系統のデータがないときは通るとみなす）
    nonisolated static func shares(_ a: StopRef, _ b: StopRef, _ c: Company) -> Bool {
        guard let ra = a.routes(c), let rb = b.routes(c), !ra.isEmpty, !rb.isEmpty else { return true }
        return !ra.isDisjoint(with: rb)
    }

    nonisolated static func sharedRoutes(_ a: StopRef, _ b: StopRef, _ c: Company) -> Set<String>? {
        guard let ra = a.routes(c), let rb = b.routes(c), !ra.isEmpty, !rb.isEmpty else { return nil }
        return ra.intersection(rb)
    }

    /// 「横浜市栄区」→「栄区」、「鎌倉市」→「鎌倉市」（住所と比べるための市区の名前）
    nonisolated static func wardKey(_ area: String) -> String {
        if let r = area.range(of: "市"), area.hasSuffix("区") { return String(area[r.upperBound...]) }
        return area
    }

    nonisolated static func cleanStopName(_ s: String) -> String {
        var t = ApproachParser.normalize(s)
        for w in ["バス停留所", "バス停", "停留所", "(バス)", "バス乗り場", "バスのりば"] {
            t = t.replacingOccurrences(of: w, with: "")
        }
        // 末尾の「(〜行き)」「〔江ノ電バス〕」「【1番のりば】」などを外す（いくつ続いても）
        while let r = t.range(of: #"\s*[\(\[〔【「][^\)\]〕】」]*[\)\]〕】」]\s*$"#, options: .regularExpression) { t.removeSubrange(r) }
        t = t.replacingOccurrences(of: "ヶ", with: "ケ").replacingOccurrences(of: "ヵ", with: "カ").replacingOccurrences(of: " ", with: "")
        return t.trimmingCharacters(in: .whitespaces)
    }
}


/// 現在地を1回だけ取る（使うときだけ許可を求める）
@MainActor
final class OneShotLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var cont: CheckedContinuation<CLLocation?, Never>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func current() async -> CLLocation? {
        if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted { return nil }
        return await withCheckedContinuation { c in
            cont = c
            if manager.authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            } else {
                manager.requestLocation()
            }
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        Task { @MainActor in
            switch m.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways: if self.cont != nil { m.requestLocation() }
            case .denied, .restricted: self.finish(nil)
            default: break
            }
        }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        let l = locs.last
        Task { @MainActor in self.finish(l) }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
    private func finish(_ l: CLLocation?) {
        cont?.resume(returning: l)
        cont = nil
    }
}


// MARK: - 画面

/// 出発地と目的地から探す（どちらも現在地・場所・バス停から選べる）
struct DestinationSearchView: View {
    @EnvironmentObject var store: TripStore
    @EnvironmentObject var directory: StopDirectory
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = RouteModel()
    @StateObject private var location = OneShotLocation()

    @Binding var origin: RoutePoint?
    @Binding var dest: RoutePoint?
    var focus: RouteFocus = .dest
    @State private var pickedBoard: NearStop?
    @State private var pickedAlight: NearStop?
    @State private var saved: UUID?
    @State private var mapPlan: RouteModel.Plan?

    var body: some View {
        NavigationStack {
            List {
                Section("出発地") {
                    PointField(placeholder: "現在地・場所・バス停", allowHere: true, point: $origin, autoFocus: focus == .origin)
                }
                Section("目的地") {
                    PointField(placeholder: "場所・バス停（例: 大船駅 ルミネ）", allowHere: false, point: $dest, autoFocus: focus == .dest)
                }
                if origin != nil || dest != nil {
                    // 乗る停留所と降りる停留所の候補を、左右に並べる
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            StopColumn(title: "乗る", point: origin, isBoard: true,
                                       stops: model.boardStops, picked: $pickedBoard, loading: model.working)
                            Divider()
                            StopColumn(title: "降りる", point: dest, isBoard: false,
                                       stops: model.alightStops, picked: $pickedAlight, loading: model.working)
                        }
                        .padding(.vertical, 4)
                    } header: {
                        Text("停留所（歩いて\(RouteModel.walkLimit)分以内）")
                    }
                }
                resultSection
            }
            .navigationTitle("探す")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await runSearch() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(origin == nil || dest == nil || model.working)
                }
            }
            .task {
                if directory.needsBuild { await directory.build() }
            }
            .task {
                // 目的地から入れるときは、出発地を現在地にしておく（あとで変えられる）
                if origin == nil, focus == .dest, let here = await location.current() {
                    origin = RoutePoint(kind: .here, title: "現在地", coordinate: here.coordinate, stop: nil)
                    writeLog("位置", String(format: "出発地を現在地に %.4f, %.4f", here.coordinate.latitude, here.coordinate.longitude))
                } else if origin != nil, dest != nil {
                    await reloadStops()
                }
            }
            .onChange(of: origin) { _, _ in pickedBoard = nil; Task { await reloadStops() } }
            .onChange(of: dest) { _, _ in pickedAlight = nil; Task { await reloadStops() } }
            .onChange(of: pickedBoard) { _, _ in Task { await runSearch() } }
            .onChange(of: pickedAlight) { _, _ in Task { await runSearch() } }
            .sheet(item: $mapPlan) { p in
                RouteMapView(plan: p, origin: origin, dest: dest, saved: saved == p.id) { save(p) }
            }
        }
    }

    @ViewBuilder private var resultSection: some View {
        if origin != nil && dest != nil {
            Section {
                if model.working {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(model.progress.total > 0 ? "調べています（\(model.progress.done)/\(model.progress.total)）" : "調べています…")
                            .foregroundStyle(.secondary)
                    }
                }
                if let n = model.note { Text(n).font(.subheadline).foregroundStyle(.secondary) }
                ForEach(model.plans.filter(\.hasBus)) { (p: RouteModel.Plan) in
                    RoutePlanCard(plan: p, destTitle: dest?.title ?? "", saved: saved == p.id, onMap: { mapPlan = p }) { save(p) }
                }
                if model.lookingFarther {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("バスで目的地にいちばん近づける所を探しています（\(model.progress.done)/\(model.progress.total)）")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let f = model.farthest {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("バスで行けるのはここまで", systemImage: "flag.checkered")
                            .font(.subheadline.weight(.bold)).foregroundStyle(.orange)
                        Text("\(f.alight.stop.name)まで直通で行けます。そこから\(dest?.title ?? "目的地")まで、まだ約\(farText)あります（歩くと\(f.alight.walkMinutes)分ほど）。")
                            .font(.caption).foregroundStyle(.secondary)
                        RoutePlanCard(plan: f, destTitle: dest?.title ?? "", saved: saved == f.id, showsWalkToDest: false, onMap: { mapPlan = f }) { save(f) }
                    }
                }
                let none = model.plans.filter { !$0.hasBus }
                if !none.isEmpty && !model.working {
                    DisclosureGroup("直通のない組み合わせ（\(none.count)）") {
                        ForEach(none) { (p: RouteModel.Plan) in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(p.board.stop.name) → \(p.alight.stop.name)").font(.subheadline)
                                Text(p.status.map { "\($0.key.label): \($0.value)" }.sorted().joined(separator: "　"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .font(.subheadline)
                }
            } header: {
                Text("行き方")
            }
        }
    }

    private var farText: String {
        guard let m = model.farthestMeters else { return "?" }
        return m >= 1000 ? String(format: "%.1fkm", m / 1000) : "\(Int(m))m"
    }

    private func reloadStops() async {
        await model.loadStops(origin: origin, dest: dest, directory: directory)
        await runSearch()
    }

    private func runSearch() async {
        guard let o = origin, let d = dest, !model.working else { return }
        await model.search(origin: o, dest: d, pickedBoard: pickedBoard, pickedAlight: pickedAlight, directory: directory)
    }

    private func save(_ p: RouteModel.Plan) {
        let toPlace = dest?.kind != .stop
        store.add(Trip(start: p.board.stop, goal: p.alight.stop,
                       destination: toPlace ? dest?.title : nil,
                       walkMinutes: toPlace ? p.alight.walkMinutes : nil))
        saved = p.id
        writeLog("探す", "区間を登録: \(p.board.stop.name) → \(p.alight.stop.name)")
    }
}

/// 出発地・目的地の入力欄（現在地・地図の場所・バス停の候補を出す）
struct PointField: View {
    let placeholder: String
    let allowHere: Bool
    @Binding var point: RoutePoint?
    var autoFocus = false
    @EnvironmentObject var directory: StopDirectory
    @StateObject private var places = PlaceCompleter()
    @StateObject private var location = OneShotLocation()
    @State private var text = ""
    @State private var editing = false
    @State private var locating = false
    @State private var locNote: String?

    init(placeholder: String, allowHere: Bool, point: Binding<RoutePoint?>, autoFocus: Bool = false) {
        self.placeholder = placeholder
        self.allowHere = allowHere
        self._point = point
        self.autoFocus = autoFocus
        self._editing = State(initialValue: autoFocus)
    }

    var body: some View {
        if let p = point, !editing {
            HStack(spacing: 10) {
                Image(systemName: p.icon).foregroundStyle(p.kind == .stop ? Color.orange : Color.accentColor).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.title).font(.body.weight(.semibold))
                    Text(kindLabel(p)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("変える") { text = ""; editing = true }.buttonStyle(.borderless)
            }
        } else {
            StopTextField(text: $text, placeholder: placeholder, isActive: editing, focusOnAppear: autoFocus) { editing = true }
                .frame(height: 34)
                .onChange(of: text) { _, new in editing = true; places.type(new) }
            if allowHere {
                Button { Task { await useHere() } } label: {
                    HStack {
                        Label("現在地", systemImage: "location.fill")
                        Spacer()
                        if locating { ProgressView() }
                    }
                }
                if let n = locNote { Text(n).font(.caption).foregroundStyle(.secondary) }
            }
            if !text.isEmpty {
                if allowHere {
                ForEach(directory.search(text, limit: allowHere ? 4 : 3), id: \.stop.id) { (e: StopDirectory.Entry) in
                    Button { Task { await chooseStop(e.stop) } } label: {
                        suggestion(icon: "bus.fill", tint: .orange, title: e.stop.name, sub: stopSub(e.stop))
                    }
                }
                ForEach(places.completions, id: \.self) { (c: MKLocalSearchCompletion) in
                    Button { Task { await choosePlace(c) } } label: {
                        suggestion(icon: "mappin.circle.fill", tint: .accentColor, title: c.title, sub: c.subtitle)
                    }
                }
                } else {
                ForEach(places.completions, id: \.self) { (c: MKLocalSearchCompletion) in
                    Button { Task { await choosePlace(c) } } label: {
                        suggestion(icon: "mappin.circle.fill", tint: .accentColor, title: c.title, sub: c.subtitle)
                    }
                }
                ForEach(directory.search(text, limit: allowHere ? 4 : 3), id: \.stop.id) { (e: StopDirectory.Entry) in
                    Button { Task { await chooseStop(e.stop) } } label: {
                        suggestion(icon: "bus.fill", tint: .orange, title: e.stop.name, sub: stopSub(e.stop))
                    }
                }
                }
            }
            if point != nil {
                Button("やめる") { editing = false }.font(.caption)
            }
        }
    }

    private func stopSub(_ s: StopRef) -> String {
        let companies: String = s.companies.map(\.label).joined(separator: "・")
        if let a = s.area { return "バス停・\(companies)・\(a)" }
        return "バス停・\(companies)"
    }

    private func kindLabel(_ p: RoutePoint) -> String {
        switch p.kind {
        case .here: return "現在地"
        case .place: return "地図の場所"
        case .stop: return "バス停・" + (p.stop?.companies.map(\.label).joined(separator: "・") ?? "")
        }
    }

    private func suggestion(icon: String, tint: Color, title: String, sub: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(.primary)
                if !sub.isEmpty { Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }

    private func choose(_ p: RoutePoint) {
        point = p
        editing = false
        text = ""
        places.completions = []
        writeLog("探す", "\(allowHere ? "出発地" : "目的地")を選んだ: \(p.title)（\(kindLabel(p))）")
    }

    /// バス停を選んだら、国土数値情報のデータからそのバス停の位置と系統を付ける
    private func chooseStop(_ stop: StopRef) async {
        let located = await BusData.shared.locate(stop)
        writeLog("データ", "バス停の位置 \(stop.name): " + (located.coordinate.map { String(format: "%.4f, %.4f", $0.latitude, $0.longitude) } ?? "決められず"))
        choose(RoutePoint(kind: .stop, title: stop.name, coordinate: located.coordinate, stop: located))
    }

    private func choosePlace(_ c: MKLocalSearchCompletion) async {
        guard let item = await places.resolve(c) else { locNote = "場所が見つかりませんでした"; return }
        choose(RoutePoint(kind: .place, title: item.name ?? c.title, coordinate: item.placemark.coordinate, stop: nil))
    }

    private func useHere() async {
        locating = true
        locNote = nil
        defer { locating = false }
        guard let here = await location.current() else {
            locNote = "現在地が使えませんでした（設定で位置情報を許可するか、場所やバス停で選べます）"
            writeLog("位置", "現在地が取れなかった")
            return
        }
        writeLog("位置", String(format: "現在地 %.4f, %.4f（誤差%.0fm）", here.coordinate.latitude, here.coordinate.longitude, here.horizontalAccuracy))
        choose(RoutePoint(kind: .here, title: "現在地", coordinate: here.coordinate, stop: nil))
    }
}

/// 乗る側・降りる側の停留所の候補を1列で（左右に2つ並べて使う）
struct StopColumn: View {
    let title: String
    let point: RoutePoint?
    let isBoard: Bool
    let stops: [NearStop]
    @Binding var picked: NearStop?
    let loading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.bold)).foregroundStyle(isBoard ? Color.accentColor : Color.red)
            if let p = point, p.kind == .stop {
                // バス停そのものを選んだとき
                cell(name: p.title, sub: "この停留所", selected: true) {}
            } else if point == nil {
                Text(isBoard ? "出発地を選ぶと出ます" : "目的地を選ぶと出ます")
                    .font(.caption).foregroundStyle(.secondary)
            } else if stops.isEmpty {
                Text(loading ? "探しています…" : "15分以内にありません")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                cell(name: "おまかせ", sub: "近い\(min(5, stops.count))か所", selected: picked == nil) { picked = nil }
                ForEach(stops.prefix(8)) { s in
                    cell(name: s.stop.name, sub: walkText(s), selected: picked?.id == s.id) { picked = s }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func walkText(_ s: NearStop) -> String {
        "歩いて\(s.walkMinutes)分" + (s.estimated ? "（目安）" : "")
    }

    private func cell(name: String, sub: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.subheadline.weight(selected ? .bold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2).minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.15) : Color(.tertiarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }
}

/// 歩いて行ける停留所の候補。選ばなければ近い順に全部調べる
struct StopChoiceSection: View {
    let title: String
    let stops: [NearStop]
    @Binding var picked: NearStop?
    let loading: Bool

    var body: some View {
        Section {
            if stops.isEmpty {
                Text(loading ? "停留所を探しています…" : "歩いて\(RouteModel.walkLimit)分以内に、一覧にある停留所がありません")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                row(title: "おまかせ（近い\(min(5, stops.count))か所を調べる）", sub: nil, selected: picked == nil) { picked = nil }
                ForEach(stops) { s in
                    row(title: s.stop.name, sub: detail(s), selected: picked?.id == s.id) { picked = s }
                }
            }
        } header: {
            Text(title)
        }
    }

    private func detail(_ s: NearStop) -> String {
        let walk: String = "歩いて\(s.walkMinutes)分" + (s.estimated ? "（見積もり）" : "")
        let companies: String = s.stop.companies.map(\.label).joined(separator: "・")
        return "\(walk)・\(Int(s.meters))m・\(companies)"
    }

    private func row(title: String, sub: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).foregroundStyle(.primary)
                    if let sub { Text(sub).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold) }
            }
        }
    }
}

/// 1つの行き方
struct RoutePlanCard: View {
    let plan: RouteModel.Plan
    let destTitle: String
    let saved: Bool
    var showsWalkToDest = true
    var onMap: (() -> Void)? = nil
    let save: () -> Void
    private func hm(_ d: Date?) -> String { d?.formatted(date: .omitted, time: .shortened) ?? "--:--" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let b = plan.bus {
                HStack(alignment: .firstTextBaseline) {
                    CompanyBadge(company: b.company)
                    if let r = b.route { Text(r).font(.caption.weight(.semibold)) }
                    Text("\(b.destination ?? "?")行き").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Countdown(a: b, size: 26)
                }
                // 乗る停留所と降りる停留所を左右に並べる
                HStack(alignment: .top, spacing: 6) {
                    StopBox(label: "乗る", name: plan.board.stop.name, time: "\(hm(b.departAt))発",
                            walk: plan.board.walkMinutes > 0 ? "歩いて\(plan.board.walkMinutes)分" : nil, tint: .accentColor)
                    Image(systemName: "arrow.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                        .padding(.top, 22)
                    StopBox(label: "降りる", name: plan.alight.stop.name, time: "\(hm(b.arriveAt))着",
                            walk: plan.alight.walkMinutes > 0 ? "そこから歩いて\(plan.alight.walkMinutes)分" + (plan.alight.estimated ? "（目安）" : "") : nil, tint: .red)
                }
                ArrivalLine(plan: plan, destTitle: destTitle)
            }
            HStack(spacing: 18) {
                if let onMap {
                    Button(action: onMap) { Label("地図で見る", systemImage: "map") }
                        .buttonStyle(.borderless)
                }
                Button(action: save) {
                    Label(saved ? "登録しました" : "この区間を一覧に登録", systemImage: saved ? "checkmark" : "plus")
                }
                .buttonStyle(.borderless)
                .disabled(saved)
            }
            .font(.subheadline.weight(.semibold))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { onMap?() }
    }

    private func step(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).frame(width: 16).foregroundStyle(.secondary)
            Text(text)
        }
    }
}


/// 乗る・降りる停留所の箱（左右に並べて使う）
struct StopBox: View {
    let label: String
    let name: String
    let time: String
    let walk: String?
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2.weight(.bold)).foregroundStyle(tint)
            Text(name).font(.subheadline.weight(.semibold))
                .lineLimit(2).minimumScaleFactor(0.8).fixedSize(horizontal: false, vertical: true)
            Text(time).font(.caption.monospacedDigit())
            if let walk {
                Label(walk, systemImage: "figure.walk").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
    }
}


/// 目的地に着く時刻（バスを降りてからの歩きも足す）
struct ArrivalLine: View {
    let plan: RouteModel.Plan
    let destTitle: String
    private func hm(_ d: Date?) -> String { d?.formatted(date: .omitted, time: .shortened) ?? "--:--" }

    var body: some View {
        if let b = plan.bus, let busArr = b.arriveAt {
            let walk = plan.alight.walkMinutes
            let arr = plan.arriveAt ?? busArr.addingTimeInterval(Double(walk) * 60)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "flag.checkered").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(destTitle.isEmpty ? "目的地" : destTitle)に \(hm(arr)) ごろ着")
                        .font(.subheadline.weight(.bold))
                    if walk > 0 {
                        Text("バス \(hm(busArr))着 ＋ 歩いて\(walk)分" + (plan.alight.estimated ? "（歩きは目安）" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
