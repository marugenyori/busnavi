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
                                      style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round, dash: busIsStraight ? [8, 8] : []))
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
                VStack(alignment: .leading, spacing: 4) {
                    if plan.board.walkMinutes > 0 {
                        step("figure.walk", .blue, "\(origin?.title ?? "出発地")から\(plan.board.stop.name)まで歩いて\(plan.board.walkMinutes)分")
                    }
                    step("bus.fill", color, "\(plan.board.stop.name) \(hm(b.departAt))発 → \(plan.alight.stop.name) \(hm(b.arriveAt))着")
                    if plan.alight.walkMinutes > 0 {
                        step("figure.walk", .blue, "\(plan.alight.stop.name)から\(dest?.title ?? "目的地")まで歩いて\(plan.alight.walkMinutes)分")
                    }
                }
                .font(.subheadline)
            }
            // バスの線は推定だと分かるように
            Label(busIsStraight
                  ? "バスの線は、乗る所と降りる所を直線で結んだだけです。実際に走る道は違います。"
                  : "バスの線は、車の道順から推した線です（推定）。実際に走る道とは違うことがあります。",
                  systemImage: "info.circle")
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

    private func step(_ icon: String, _ tint: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 18)
            Text(text)
        }
    }

    private func loadLines() async {
        defer { loading = false }
        async let a = Self.route(originC, boardC, .walking)
        async let b = Self.route(boardC, alightC, .automobile)
        async let c = Self.route(alightC, destC, .walking)
        walkIn = await a
        let bus = await b
        walkOut = await c
        if let bus {
            busLine = bus
        } else if let s = boardC, let e = alightC {
            busLine = MKPolyline(coordinates: [s, e], count: 2)
            busIsStraight = true
        }
        writeLog("地図", "行き方の地図: 歩き\(walkIn == nil ? "なし" : "あり")・バス\(busIsStraight ? "直線" : (busLine == nil ? "なし" : "道なり(推定)"))・歩き\(walkOut == nil ? "なし" : "あり")")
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
