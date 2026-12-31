import SwiftUI
import MapKit

/// 行き方を地図の上に乗せて見せる
struct RouteMapView: View {
    let plan: RouteModel.Plan
    let origin: RoutePoint?
    let dest: RoutePoint?
    let saved: Bool
    let save: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var position: MapCameraPosition = .automatic
    @State private var walkIn: MKPolyline?
    @State private var walkOut: MKPolyline?
    @State private var busLine: MKPolyline?
    @State private var busIsStraight = false
    @State private var midStops: [(name: String, coord: CLLocationCoordinate2D)] = []
    @State private var stopCount = 0
    @State private var roadSegments = 0
    @State private var totalSegments = 0
    @State private var loading = true

    private var boardC: CLLocationCoordinate2D? {
        plan.board.stop.coordinate ?? (origin?.kind == .stop ? origin?.coordinate : nil)
    }
    private var alightC: CLLocationCoordinate2D? {
        plan.alight.stop.coordinate ?? (dest?.kind == .stop ? dest?.coordinate : nil)
    }
    private var originC: CLLocationCoordinate2D? { origin?.kind == .stop ? nil : origin?.coordinate }
    private var destC: CLLocationCoordinate2D? { dest?.kind == .stop ? nil : dest?.coordinate }
    private var color: Color { plan.bus?.company.color ?? .blue }
    private func hm(_ d: Date?) -> String { d?.formatted(date: .omitted, time: .shortened) ?? "--:--" }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                map
                panel
            }
            .navigationTitle("\(plan.board.stop.name) → \(plan.alight.stop.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("閉じる") { dismiss() } }
            }
            .task { await loadLines() }
        }
    }

    private var map: some View {
        Map(position: $position) {
            if let l = walkIn {
                MapPolyline(l).stroke(Color.blue, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [1, 7]))
            }
            if let l = busLine {
                MapPolyline(l).stroke(color.opacity(0.85),
                                      style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            }
            ForEach(Array(midStops.enumerated()), id: \.offset) { _, st in
                Annotation(st.name, coordinate: st.coord) {
                    Circle().fill(Color.white).frame(width: 9, height: 9)
                        .overlay(Circle().stroke(color, lineWidth: 2.5))
                }
                .annotationTitles(.hidden)
            }
            if let l = walkOut {
                MapPolyline(l).stroke(Color.blue, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [1, 7]))
            }
            if let c = originC {
                Annotation(origin?.title ?? "出発地", coordinate: c) {
                    Circle().fill(Color.accentColor).frame(width: 16, height: 16)
                        .overlay(Circle().stroke(.white, lineWidth: 3))
                }
            }
            if let c = boardC {
                Marker("\(plan.board.stop.name)（乗る）", systemImage: "bus.fill", coordinate: c).tint(color)
            }
            if let c = alightC {
                Marker("\(plan.alight.stop.name)（降りる）", systemImage: "bus.fill", coordinate: c).tint(color)
            }
            if let c = destC {
                Marker(dest?.title ?? "目的地", systemImage: "mappin", coordinate: c).tint(.red)
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
        .mapControls { MapCompass(); MapScaleView() }
        .overlay(alignment: .top) {
            if loading {
                Label("道を調べています…", systemImage: "map")
                    .font(.caption).padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(.regularMaterial)).padding(.top, 8)
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let b = plan.bus {
                HStack(alignment: .firstTextBaseline) {
                    CompanyBadge(company: b.company)
                    if let r = b.route { Text(r).font(.caption.weight(.semibold)) }
                    Text("\(b.destination ?? "?")行き").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Countdown(a: b, size: 26)
                }
                HStack(alignment: .top, spacing: 6) {
                    StopBox(label: "乗る", name: plan.board.stop.name, time: "\(hm(b.departAt))発",
                            walk: plan.board.walkMinutes > 0 ? "歩いて\(plan.board.walkMinutes)分" : nil, tint: .accentColor)
                    Image(systemName: "arrow.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                        .padding(.top, 22)
                    StopBox(label: "降りる", name: plan.alight.stop.name, time: "\(hm(b.arriveAt))着",
                            walk: plan.alight.walkMinutes > 0 ? "そこから歩いて\(plan.alight.walkMinutes)分" + (plan.alight.estimated ? "（目安）" : "") : nil, tint: .red)
                }
                ArrivalLine(plan: plan, destTitle: dest?.title ?? "")
            }
            // バスの線は推定だと分かるように
            Label(lineNote, systemImage: "info.circle")
                .font(.caption2).foregroundStyle(.secondary)
            Button(action: save) {
                Label(saved ? "登録しました" : "この区間を一覧に登録", systemImage: saved ? "checkmark" : "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(saved)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground))
    }

    private var lineNote: String {
        if loading { return "バスの通る停留所を調べています…" }
        if busLine != nil {
            let company = plan.bus?.company.label ?? ""
            if roadSegments == totalSegments {
                return "バスの線は、\(company)のサイトの停留所の順番どおりに、路線の道に沿ってつないだ線です（途中\(max(0, stopCount - 2))停留所）。\(BusData.credit)。"
            }
            return "バスの線は、\(company)のサイトの停留所の順番どおりにつないだ線です。\(totalSegments)区間のうち\(roadSegments)区間は路線の道に沿い、残りはまっすぐつないでいます。\(BusData.credit)。"
        }
        return "バスの通る停留所が取れなかったので、線は出していません（乗る所と降りる所の印だけ）。"
    }

    private func step(_ icon: String, _ tint: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 18)
            Text(text)
        }
    }

    private func loadLines() async {
        defer { loading = false }
        // バスの区間は、車の道順で推すと実際と違うので線を引かない（乗る所と降りる所の印だけ）
        async let a = Self.route(originC, boardC, .walking)
        async let c = Self.route(alightC, destC, .walking)
        walkIn = await a
        walkOut = await c
        // 会社のサイトから通る停留所の順番を取り、地図で位置を探して、順につなぐ
        if let bus = plan.bus, let s = boardC, let e = alightC {
            let trip = Trip(start: plan.board.stop, goal: plan.alight.stop)
            let names = await RouteStops.names(for: bus, trip: trip)
            stopCount = names.count
            await BusData.shared.ready()
            let located = RouteStops.locate(names, company: bus.company, first: s, last: e)
            if located.count >= 2 {
                let line = await RouteStops.roadLine(located.map(\.coord), company: bus.company)
                busLine = MKPolyline(coordinates: line.coords, count: line.coords.count)
                roadSegments = line.onRoad
                totalSegments = located.count - 1
                midStops = Array(located.dropFirst().dropLast())
            }
        }
        writeLog("地図", "行き方の地図: 歩き\(walkIn == nil ? "なし" : "あり")・歩き\(walkOut == nil ? "なし" : "あり")")
    }

    private static func route(_ from: CLLocationCoordinate2D?, _ to: CLLocationCoordinate2D?, _ type: MKDirectionsTransportType) async -> MKPolyline? {
        guard let from, let to else { return nil }
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        req.transportType = type
        return try? await MKDirections(request: req).calculate().routes.first?.polyline
    }
}
