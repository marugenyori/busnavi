import SwiftUI
import MapKit
import CoreLocation

/// 目的地（店・施設・住所など）から、近くの停留所と直通のバスを探す
@MainActor
final class DestinationModel: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    struct Plan: Identifiable {
        let id = UUID()
        var stop: StopRef
        var straightMeters: Double
        var walkMinutes: Int?
        var walkMeters: Double?
        var status: [Company: String] = [:]
        var next: Approach?
        var hasBus: Bool { next != nil }
    }

    @Published var completions: [MKLocalSearchCompletion] = []
    @Published var destination: MKMapItem?
    @Published var plans: [Plan] = []
    @Published var working = false
    @Published var note: String?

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
        Task { @MainActor in self.completions = Array(r.prefix(12)) }
    }
    nonisolated func completer(_ c: MKLocalSearchCompleter, didFailWithError error: Error) {}

    /// 候補を選んだら、場所を決めて、近くの停留所と便を調べる
    func choose(_ c: MKLocalSearchCompletion, start: StopRef?, directory: StopDirectory) async {
        working = true
        note = nil
        defer { working = false }
        let req = MKLocalSearch.Request(completion: c)
        guard let item = try? await MKLocalSearch(request: req).start().mapItems.first else {
            note = "場所が見つかりませんでした"
            return
        }
        destination = item
        await findPlans(start: start, directory: directory)
    }

    func findPlans(start: StopRef?, directory: StopDirectory) async {
        guard let item = destination else { return }
        working = true
        defer { working = false }
        let stops = await Self.nearbyStops(item.placemark.coordinate, radius: 900, directory: directory)
        if stops.isEmpty {
            plans = []
            note = "近くに、一覧にある停留所が見つかりませんでした"
            return
        }
        plans = stops.map { Plan(stop: $0.stop, straightMeters: $0.meters) }
        guard let start else {
            note = "乗る停留所を選ぶと、直通のバスを調べます"
            await addWalking(to: item)
            return
        }
        note = nil
        // 近くの停留所ごとに、乗る停留所からの直通の便を2社で確かめる
        await withTaskGroup(of: (Int, [Company: String], Approach?).self) { group in
            for (i, p) in plans.enumerated() {
                let trip = Trip(start: start, goal: p.stop)
                group.addTask { @MainActor in
                    var st: [Company: String] = [:]
                    var best: Approach?
                    if trip.companies.isEmpty { return (i, st, nil) }
                    for c in trip.companies {
                        let r = await BoardModel.fetch(trip, c)
                        if let a = r.found.min(by: { ($0.minutesLeft() ?? 9999) < ($1.minutesLeft() ?? 9999) }) {
                            st[c] = "直通あり"
                            if best == nil || (a.minutesLeft() ?? 9999) < (best!.minutesLeft() ?? 9999) { best = a }
                        } else if r.text == nil {
                            st[c] = "確かめられませんでした"
                        } else {
                            st[c] = "直通なし"
                        }
                    }
                    return (i, st, best)
                }
            }
            for await (i, st, best) in group {
                plans[i].status = st
                plans[i].next = best
            }
        }
        plans.sort { (a: Plan, b: Plan) -> Bool in
            if a.hasBus != b.hasBus { return a.hasBus }
            return a.straightMeters < b.straightMeters
        }
        if !plans.contains(where: { $0.hasBus }) {
            note = "\(start.name)から、この近くへ行く直通のバスは見つかりませんでした（乗り換えが要ります）"
        }
        await addWalking(to: item)
    }

    /// 停留所から目的地まで歩く時間（Appleの地図の徒歩ルート）
    private func addWalking(to item: MKMapItem) async {
        for i in plans.indices.prefix(6) {
            let req = MKDirections.Request()
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: plans[i].stop.coordinate ?? item.placemark.coordinate))
            req.destination = item
            req.transportType = .walking
            if let r = try? await MKDirections(request: req).calculateETA() {
                plans[i].walkMinutes = Int((r.expectedTravelTime / 60).rounded(.up))
                plans[i].walkMeters = r.distance
            }
        }
    }

    /// 場所のまわりの、Appleの地図にあるバス停（公共交通）を探し、2社の停留所の一覧と名前で突き合わせる
    static func nearbyStops(_ center: CLLocationCoordinate2D, radius: Double, directory: StopDirectory)
        async -> [(stop: StopRef, meters: Double)] {
        let req = MKLocalPointsOfInterestRequest(center: center, radius: radius)
        req.pointOfInterestFilter = MKPointOfInterestFilter(including: [.publicTransport])
        guard let items = try? await MKLocalSearch(request: req).start().mapItems else { return [] }
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        var out: [(stop: StopRef, meters: Double)] = []
        var seen = Set<String>()
        for it in items {
            guard let raw = it.name else { continue }
            let name = cleanStopName(raw)
            let pm = it.placemark
            let place = (pm.locality ?? "") + (pm.subLocality ?? "")
            let matches = directory.entries.filter { $0.stop.name == name || ($0.stop.enodenName.map { cleanStopName($0) } == name) }
            // 同じ名前が別の市にもあるときは、市区が合うものを選ぶ
            let local = matches.filter { e in
                guard let a = e.stop.area else { return true }
                return place.isEmpty || a.contains(pm.locality ?? "@") || place.contains(a)
            }
            for e in (local.isEmpty ? matches : local) where !seen.contains(e.stop.id) {
                seen.insert(e.stop.id)
                var s = e.stop
                s.lat = pm.coordinate.latitude
                s.lng = pm.coordinate.longitude
                let m = CLLocation(latitude: pm.coordinate.latitude, longitude: pm.coordinate.longitude).distance(from: here)
                out.append((s, m))
            }
        }
        out.sort { $0.meters < $1.meters }
        return Array(out.prefix(8))
    }

    static func cleanStopName(_ s: String) -> String {
        var t = ApproachParser.normalize(s)
        for w in ["バス停留所", "バス停", "停留所", "(バス)", "バス乗り場", "バスのりば"] {
            t = t.replacingOccurrences(of: w, with: "")
        }
        // 末尾の「(〜行き)」「(1番のりば)」などを外す
        if let r = t.range(of: #"\s*\([^)]*\)$"#, options: .regularExpression) { t.removeSubrange(r) }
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

struct DestinationSearchView: View {
    @EnvironmentObject var store: TripStore
    @EnvironmentObject var directory: StopDirectory
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = DestinationModel()
    @StateObject private var location = OneShotLocation()

    @State private var destText = ""
    @State private var startText = ""
    @State private var start: StopRef?
    @State private var editingStart = false
    @State private var nearMe: [StopRef] = []
    @State private var locNote: String?

    var body: some View {
        NavigationStack {
            List {
                startSection
                destSection
                resultSection
            }
            .navigationTitle("目的地から探す")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
            }
            .task { if directory.needsBuild { await directory.build() } }
        }
    }

    // 乗る停留所
    private var startSection: some View {
        Section("乗る停留所") {
            HStack {
                StopTextField(text: $startText, placeholder: "停留所名（ひらがなでも）", isActive: editingStart) {
                    editingStart = true
                }
                .frame(height: 34)
                if start != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            .onChange(of: startText) { _, new in
                if let s = start, s.name != new { start = nil }
                editingStart = true
            }
            if editingStart && start == nil && !startText.isEmpty {
                ForEach(directory.search(startText, limit: 8), id: \.stop.id) { (e: StopDirectory.Entry) in
                    CandidateRow(stop: e.stop) { pickStart(e.stop) }
                }
            }
            Button { Task { await useCurrentLocation() } } label: {
                Label("現在地の近くの停留所から選ぶ", systemImage: "location")
            }
            if let n = locNote { Text(n).font(.caption).foregroundStyle(.secondary) }
            ForEach(nearMe, id: \.id) { (s: StopRef) in
                CandidateRow(stop: s) { pickStart(s) }
            }
        }
    }

    // 目的地
    private var destSection: some View {
        Section("目的地（店・施設・駅・住所）") {
            TextField("例: 大船駅 ルミネ", text: $destText)
                .onChange(of: destText) { _, new in
                    editingStart = false
                    model.type(new)
                }
            if model.destination == nil || destText != (model.destination?.name ?? "") {
                ForEach(model.completions, id: \.self) { (c: MKLocalSearchCompletion) in
                    Button {
                        destText = c.title
                        model.completions = []
                        Task { await model.choose(c, start: start, directory: directory) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(c.title).foregroundStyle(.primary)
                            if !c.subtitle.isEmpty { Text(c.subtitle).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }
    }

    // 結果
    private var resultSection: some View {
        Section {
            if model.working { HStack { ProgressView(); Text("調べています…").foregroundStyle(.secondary) } }
            if let n = model.note { Text(n).font(.subheadline).foregroundStyle(.secondary) }
            ForEach(model.plans) { (p: DestinationModel.Plan) in
                PlanRow(plan: p, canSave: start != nil) { save(p) }
            }
        } header: {
            if let d = model.destination?.name { Text("\(d)の近くの停留所") }
        }
    }

    private func pickStart(_ s: StopRef) {
        start = s
        startText = s.name
        editingStart = false
        nearMe = []
        if model.destination != nil {
            Task { await model.findPlans(start: s, directory: directory) }
        }
    }

    private func useCurrentLocation() async {
        locNote = "現在地を調べています…"
        guard let here = await location.current() else {
            locNote = "現在地が使えませんでした。停留所の名前で選べます"
            return
        }
        let found = await DestinationModel.nearbyStops(here.coordinate, radius: 700, directory: directory)
        nearMe = found.map(\.stop)
        locNote = found.isEmpty ? "近くに、一覧にある停留所が見つかりませんでした" : nil
    }

    private func save(_ p: DestinationModel.Plan) {
        guard let s = start else { return }
        store.add(Trip(start: s, goal: p.stop, destination: model.destination?.name, walkMinutes: p.walkMinutes))
        dismiss()
    }
}

struct PlanRow: View {
    let plan: DestinationModel.Plan
    let canSave: Bool
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(plan.stop.name).font(.headline)
                Spacer()
                if let a = plan.next, let m = a.minutesLeft() {
                    Text(m == 0 ? "まもなく" : "あと\(m)分").font(.title3.monospacedDigit().bold())
                }
            }
            HStack(spacing: 8) {
                if let w = plan.walkMinutes {
                    Label("降りて歩いて\(w)分" + (plan.walkMeters.map { "（\(Int($0))m）" } ?? ""), systemImage: "figure.walk")
                } else {
                    Label("目的地まで約\(Int(plan.straightMeters))m（直線）", systemImage: "figure.walk")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let a = plan.next {
                Text("\(a.company.label) \(a.route ?? "") \(a.destination.map { "\($0)行き" } ?? "")")
                    .font(.caption)
            }
            if !plan.status.isEmpty {
                Text(plan.status.map { "\($0.key.label): \($0.value)" }.sorted().joined(separator: "　"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if canSave && plan.hasBus {
                Button("この区間を登録", action: save).font(.subheadline.bold()).buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }
}
