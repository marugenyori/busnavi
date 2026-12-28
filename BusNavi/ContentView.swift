import SwiftUI

@MainActor
final class BoardModel: ObservableObject {
    @Published var approaches: [Approach] = []
    @Published var problems: [String: String] = [:]   // "tripID-company" → 一言
    @Published var rawTexts: [String: String] = [:]
    @Published var updatedAt: Date?
    @Published var loading = false
    @Published var lastSeconds: Double?               // 前回の読み込みにかかった秒数
    private let cacheKey = "lastApproaches.v2"
    private let cacheTimeKey = "lastApproachesAt.v2"

    init() {
        // 前回の結果をすぐ出す（時刻から「あと何分」を計算し直す）
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let old = try? JSONDecoder().decode([Approach].self, from: data) {
            let now = Date()
            approaches = old.filter { ($0.departAt ?? now) > now.addingTimeInterval(-60) }
            updatedAt = UserDefaults.standard.object(forKey: cacheTimeKey) as? Date
        }
    }

    static func key(_ t: Trip, _ c: Company) -> String { "\(t.id.uuidString)-\(c.rawValue)" }

    private struct Job: Sendable { let trip: Trip; let company: Company; let url: URL }
    private struct Result: Sendable { let key: String; let text: String?; let found: [Approach] }

    func refresh(_ trips: [Trip]) async {
        guard !loading else { return }
        loading = true
        let started = Date()
        defer {
            loading = false
            lastSeconds = Date().timeIntervalSince(started)
        }
        let jobs = trips.flatMap { t in t.companies.compactMap { c in t.url(for: c).map { Job(trip: t, company: c, url: $0) } } }
        var fresh: [String: [Approach]] = [:]
        var probs: [String: String] = [:]

        // 全部いっしょに読みに行き、届いた順に画面に足していく
        await withTaskGroup(of: Result.self) { group in
            for j in jobs {
                group.addTask { await Self.load(j) }
            }
            for await r in group {
                if let text = r.text { rawTexts[r.key] = text }
                fresh[r.key] = r.found
                if r.text == nil {
                    probs[r.key] = "読み込めませんでした"
                } else if r.found.isEmpty {
                    probs[r.key] = (r.text ?? "").contains("見つかりません") ? "この区間を走るバスはありません" : "いま来るバスはありません"
                } else {
                    probs[r.key] = nil
                }
                // 新しく読めた区間は差し替え、まだの区間は前の表示を残す
                let doneTrips = Set(fresh.keys)
                let kept = approaches.filter { !doneTrips.contains(Self.key(tripID: $0.tripID, $0.company)) }
                approaches = (kept + fresh.values.flatMap { $0 })
                    .sorted { ($0.minutesLeft() ?? 9999) < ($1.minutesLeft() ?? 9999) }
                problems = probs
            }
        }
        // 登録から外した区間の古い表示は消す
        let ids = Set(trips.map(\.id))
        approaches.removeAll { !ids.contains($0.tripID) }
        updatedAt = Date()
        if let data = try? JSONEncoder().encode(approaches) {
            UserDefaults.standard.set(data, forKey: cacheKey)
            UserDefaults.standard.set(updatedAt, forKey: cacheTimeKey)
        }
    }

    static func key(tripID: UUID, _ c: Company) -> String { "\(tripID.uuidString)-\(c.rawValue)" }

    /// 1つの区間・1つの会社のバスを読む（目的地検索からも使う）
    static func fetch(_ trip: Trip, _ company: Company) async -> (text: String?, found: [Approach]) {
        guard let url = trip.url(for: company) else { return (nil, []) }
        let r = await load(Job(trip: trip, company: company, url: url))
        return (r.text, r.found)
    }

    private static func load(_ j: Job) async -> Result {
        let k = key(j.trip, j.company)
        do {
            switch j.company {
            case .kanachu:
                // 神奈中はHTMLに中身が書かれているので、WebViewを使わず直接読む（速い）
                if let r = try? await HTMLText.fetch(j.url) {
                    let html = r.html, text = r.text
                    let found = ApproachParser.parseKanachu(text, html: html, trip: j.trip)
                    if !found.isEmpty || text.contains("最終更新") || text.contains("ありません") {
                        var debug = text
                        // 位置が分からなかったときは、直すための手がかりとしてHTMLの一部も残す
                        if found.contains(where: { $0.notDeparted != true && $0.position == nil }),
                           let r = html.range(of: "早い順") {
                            debug += "\n\n----- HTML（位置の手がかり）-----\n" + String(html[r.lowerBound...].prefix(4000))
                        }
                        return Result(key: k, text: debug, found: found)
                    }
                }
                // 読めなかったときだけWebViewで読み直す
                let text = try await PageTextFetcher().fetchText(j.url, markers: ApproachParser.kanachuMarkers)
                return Result(key: k, text: text, found: ApproachParser.parseKanachu(text, trip: j.trip))
            case .enoden:
                // 江ノ電はページを開いてからJavaScriptで中身を描くのでWebViewで読む
                let text = try await PageTextFetcher().fetchText(j.url, markers: ApproachParser.enodenMarkers)
                return Result(key: k, text: text, found: ApproachParser.parseEnoden(text, trip: j.trip))
            }
        } catch {
            return Result(key: k, text: nil, found: [])
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var store: TripStore
    @EnvironmentObject var directory: StopDirectory
    @StateObject private var board = BoardModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showAdd = false
    @State private var showDest = false
    @State private var showDebug = false
    @State private var filter: UUID? = nil   // nil = まとめて
    private let timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private var shown: [Approach] {
        board.approaches.filter { filter == nil || $0.tripID == filter }
    }

    var body: some View {
        NavigationStack {
            List {
                if store.trips.count > 1 {
                    Section {
                        Picker("表示", selection: $filter) {
                            Text("まとめて").tag(UUID?.none)
                            ForEach(store.trips) { t in Text(t.from).tag(UUID?.some(t.id)) }
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section {
                    if shown.isEmpty {
                        Text(board.loading ? "読み込み中…" : "いま来るバスは見つかりません")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(shown.prefix(12)) { a in
                        ApproachRow(a: a, showFrom: filter == nil)
                    }
                } header: {
                    HStack {
                        if let t = board.updatedAt {
                            Text("\(t.formatted(date: .omitted, time: .shortened)) 更新")
                        }
                        if !board.loading, let sec = board.lastSeconds {
                            Text(String(format: "（%.1f秒）", sec))
                        }
                        if board.loading { ProgressView().controlSize(.mini) }
                    }
                }
                Section("登録した区間") {
                    ForEach(store.trips) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(t.title)
                                    if let d = t.destination {
                                        Text("→ \(d)" + (t.walkMinutes.map { "（歩いて\($0)分）" } ?? ""))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Menu {
                                    Button { store.flip(t) } label: { Label("乗る所と降りる所を入れ替える", systemImage: "arrow.left.arrow.right") }
                                    Button { store.addReverse(t) } label: { Label("帰り（逆向き）も追加", systemImage: "arrow.uturn.backward") }
                                } label: { Image(systemName: "arrow.left.arrow.right.circle") }
                                .buttonStyle(.borderless)
                            }
                            Text(t.companies.map(\.label).joined(separator: "・")).font(.caption).foregroundStyle(.secondary)
                            ForEach(t.companies) { c in
                                if let p = board.problems[BoardModel.key(t, c)] {
                                    Text("\(c.label): \(p)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { store.remove(at: $0) }
                    .onMove { store.move(from: $0, to: $1) }
                    Button { showAdd = true } label: { Label("区間を追加", systemImage: "plus") }
                    Button { showDest = true } label: { Label("目的地から探す", systemImage: "mappin.and.ellipse") }
                }
            }
            .refreshable { await board.refresh(store.trips) }
            .navigationTitle("バスあと何分")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("区間を追加") { showAdd = true }
                        Button("目的地から探す") { showDest = true }
                        Button("読み取った文字を見る") { showDebug = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .sheet(isPresented: $showDest) { DestinationSearchView().environmentObject(store).environmentObject(directory) }
            .sheet(isPresented: $showAdd) { AddTripView().environmentObject(store).environmentObject(directory) }
            .sheet(isPresented: $showDebug) { DebugView(board: board).environmentObject(store) }
            .task { await board.refresh(store.trips) }
            .onReceive(timer) { _ in
                guard scenePhase == .active else { return }
                Task { await board.refresh(store.trips) }
            }
            .onChange(of: scenePhase) { _, p in
                if p == .active { Task { await board.refresh(store.trips) } }
            }
            .onChange(of: store.trips) { _, new in Task { await board.refresh(new) } }
        }
    }
}

struct ApproachRow: View {
    let a: Approach
    let showFrom: Bool
    private func hm(_ d: Date?) -> String { d?.formatted(date: .omitted, time: .shortened) ?? "--:--" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                // バスの行き先（終点）をいちばん大きく
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(a.company.label)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(a.company == .enoden ? Color.green.opacity(0.25) : Color.orange.opacity(0.25))
                            .clipShape(Capsule())
                        if let r = a.route { Text(r).font(.caption.bold()) }
                    }
                    Text("\(a.destination ?? "?")行き")
                        .font(.headline)
                }
                Spacer()
                Group {
                    if a.soon || a.minutesLeft() == 0 {
                        Text("まもなく")
                    } else if let m = a.minutesLeft() {
                        Text("あと\(m)分")
                    } else {
                        Text("—")
                    }
                }
                .font(.title2.monospacedDigit().bold())
            }
            PositionView(a: a)
            // 乗る停留所 → 降りる停留所 と時刻
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("乗る").font(.caption2).foregroundStyle(.secondary)
                    Text(a.from).font(.subheadline.bold())
                    Text("\(hm(a.departAt))発").font(.caption.monospacedDigit())
                }
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text("降りる").font(.caption2).foregroundStyle(.secondary)
                    Text(a.to).font(.subheadline.bold())
                    Text("\(hm(a.arriveAt))着").font(.caption.monospacedDigit())
                }
                Spacer()
                if let late = a.delayMinutes, late > 0 {
                    Text("\(late)分遅れ").font(.caption).foregroundStyle(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// 今どこにいるか
struct PositionView: View {
    let a: Approach

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "bus.fill").foregroundStyle(a.company == .enoden ? .green : .orange)
                Text(summary).font(.subheadline)
            }
            // 神奈中: 手前の停留所を並べて、バスのいる所を目立たせる
            if let stops = a.nearStops, stops.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(stops.enumerated()), id: \.offset) { i, name in
                            if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                            let here = a.position == name && a.stopsAway == stops.count - 1 - i
                            let mine = i == stops.count - 1
                            HStack(spacing: 2) {
                                if here { Image(systemName: "bus.fill") }
                                Text(name)
                            }
                            .font(.caption2.weight(here || mine ? .bold : .regular))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(here ? Color.orange.opacity(0.3) : (mine ? Color.blue.opacity(0.15) : Color.secondary.opacity(0.1)))
                            .clipShape(Capsule())
                        }
                    }
                }
            }
        }
    }

    private var summary: String {
        if a.notDeparted == true {
            if let w = a.waitingAt { return "まだ始発の\(w)を出ていません" }
            return "まだ始発を出ていません"
        }
        if let n = a.stopsAway {
            if n == 0 { return "\(a.from)に到着しそう" }
            if let p = a.position { return "\(p)にいます（\(a.from)まであと\(n)停留所）" }
            return "\(a.from)まであと\(n)停留所"
        }
        return "どの停留所にいるかは分かりません"
    }
}

struct DebugView: View {
    @ObservedObject var board: BoardModel
    @EnvironmentObject var store: TripStore
    var body: some View {
        NavigationStack {
            List {
                ForEach(store.trips) { t in
                    ForEach(t.companies) { c in
                        Section("\(t.title)（\(c.label)）") {
                            Text(board.rawTexts[BoardModel.key(t, c)] ?? "まだ読んでいません")
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("読み取った文字")
        }
    }
}
