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
    private struct Result: Sendable {
        let key: String; let text: String?; let found: [Approach]
        var label = ""; var seconds: Double = 0; var error: String? = nil
    }

    private var running: Task<Void, Never>?
    private var runningIDs: [UUID] = []

    /// 読み直す。引っぱって更新などの呼び出し元が途中で取り消されても、読み込みは最後まで続ける
    func refresh(_ trips: [Trip]) async {
        if let r = running {
            await r.value
            // 読んでいる間に登録が変わったときだけ、もう一度読む
            if runningIDs == trips.map(\.id) || running != nil { return }
        }
        let t = Task { @MainActor in await self.doRefresh(trips) }
        running = t
        runningIDs = trips.map(\.id)
        await t.value
        running = nil
    }

    private func doRefresh(_ trips: [Trip]) async {
        loading = true
        let started = Date()
        defer {
            loading = false
            lastSeconds = Date().timeIntervalSince(started)
        }
        let jobs = trips.flatMap { t in t.companies.compactMap { c in t.url(for: c).map { Job(trip: t, company: c, url: $0) } } }
        writeLog("読込", "\(trips.count)区間・\(jobs.count)件を読みに行きます")
        var fresh: [String: [Approach]] = [:]
        var probs: [String: String] = [:]
        let before = approaches

        // 全部いっしょに読みに行き、届いた順に画面に足していく
        await withTaskGroup(of: Result.self) { group in
            for j in jobs {
                group.addTask {
                    var r = await Self.load(j)
                    // 読めなかったときは、少し待って1回だけ読み直す
                    if r.text == nil {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        let again = await Self.load(j)
                        if again.text != nil || r.error == nil { r = again }
                    }
                    return r
                }
            }
            for await r in group {
                writeLog("読込", String(format: "%@: %.1f秒、%@", r.label, r.seconds, r.text == nil ? "読めませんでした（\(r.error ?? "?")）" : "バス\(r.found.count)台"))
                if let text = r.text { rawTexts[r.key] = text }
                if r.text == nil {
                    // 読めなかった区間は、前の結果をそのまま残す（消さない）
                    let hadOld = before.contains { Self.key(tripID: $0.tripID, $0.company) == r.key }
                    probs[r.key] = "読み込めませんでした（\(r.error ?? "理由不明")）" + (hadOld ? "。前の結果を出しています" : "")
                    continue
                }
                fresh[r.key] = r.found
                if r.found.isEmpty {
                    probs[r.key] = (r.text ?? "").contains("見つかりません") ? "この区間を走るバスはありません" : "いま来るバスはありません"
                } else {
                    probs[r.key] = nil
                }
                // 新しく読めた区間は差し替え、まだの区間と読めなかった区間は前の表示を残す
                let doneTrips = Set(fresh.keys)
                let kept = approaches.filter { !doneTrips.contains(Self.key(tripID: $0.tripID, $0.company)) }
                approaches = (kept + fresh.values.flatMap { $0 })
                    .sorted { ($0.minutesLeft() ?? 9999) < ($1.minutesLeft() ?? 9999) }
                problems = probs
            }
        }
        problems = probs
        // 登録から外した区間と、もう出てしまったバスの古い表示は消す
        let ids = Set(trips.map(\.id))
        let now = Date()
        approaches.removeAll { !ids.contains($0.tripID) || ($0.departAt ?? now) < now.addingTimeInterval(-60) }
        // 1件も読めなかったときは、更新した時刻を進めない（前の結果だと分かるように）
        if !fresh.isEmpty { updatedAt = Date() }
        writeLog("読込", String(format: "読み終わり: %.1f秒、読めた %d/%d件、表示 %d台", Date().timeIntervalSince(started), fresh.count, jobs.count, approaches.count))
        if !fresh.isEmpty, let data = try? JSONEncoder().encode(approaches) {
            UserDefaults.standard.set(data, forKey: cacheKey)
            UserDefaults.standard.set(updatedAt, forKey: cacheTimeKey)
        }
    }

    /// 読めなかった理由を短い日本語にする
    nonisolated static func reason(_ e: Error) -> String {
        if e is CancellationError { return "読み込みが取り消されました" }
        if let u = e as? URLError {
            switch u.code {
            case .cancelled: return "読み込みが取り消されました"
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return "通信がつながっていません"
            case .timedOut: return "サイトの応答がありませんでした"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "サイトにつながりませんでした"
            case .badServerResponse: return "サイトがエラーを返しました"
            default: return "通信エラー \(u.code.rawValue)"
            }
        }
        return e.localizedDescription
    }

    static func key(tripID: UUID, _ c: Company) -> String { "\(tripID.uuidString)-\(c.rawValue)" }

    /// 1つの区間・1つの会社のバスを読む（目的地検索からも使う）
    static func fetch(_ trip: Trip, _ company: Company) async -> (text: String?, found: [Approach]) {
        guard let url = trip.url(for: company) else { return (nil, []) }
        let r = await load(Job(trip: trip, company: company, url: url))
        return (r.text, r.found)
    }

    private static func load(_ j: Job) async -> Result {
        let t0 = Date()
        var r = await loadRaw(j)
        r.label = "\(j.trip.title)（\(j.company.label)）"
        r.seconds = Date().timeIntervalSince(t0)
        return r
    }

    private static func loadRaw(_ j: Job) async -> Result {
        let k = key(j.trip, j.company)
        do {
            switch j.company {
            case .kanachu:
                // 神奈中はHTMLに中身が書かれているので、WebViewを使わず直接読む（速い）
                var directError: Error?
                let direct: (html: String, text: String)?
                do { direct = try await HTMLText.fetch(j.url) } catch { directError = error; direct = nil }
                if let r = direct {
                    let html = r.html, text = r.text
                    let trip = j.trip
                    let found = await Task.detached(priority: .userInitiated) { ApproachParser.parseKanachu(text, html: html, trip: trip) }.value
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
                // 取り消されたときは、WebViewで読み直しても同じなのでやめる
                if let e = directError, reason(e) == "読み込みが取り消されました" || Task.isCancelled {
                    return Result(key: k, text: nil, found: [], error: reason(e))
                }
                // 読めなかったときだけWebViewで読み直す
                let text = try await PageTextFetcher().fetchText(j.url, markers: ApproachParser.kanachuMarkers)
                let trip = j.trip
                let found = await Task.detached(priority: .userInitiated) { ApproachParser.parseKanachu(text, trip: trip) }.value
                return Result(key: k, text: text, found: found)
            case .enoden, .sotetsu, .odakyu:
                // バスナビ（江ノ電・相鉄・小田急）はページを開いてからJavaScriptで中身を描くのでWebViewで読む
                let text = try await PageTextFetcher().fetchText(j.url, markers: ApproachParser.enodenMarkers)
                let trip = j.trip, company = j.company
                let found = await Task.detached(priority: .userInitiated) { ApproachParser.parseEnoden(text, trip: trip, company: company) }.value
                return Result(key: k, text: text, found: found)
            }
        } catch {
            return Result(key: k, text: nil, found: [], error: reason(error))
        }
    }
}

// MARK: - 見た目の決まりごと

extension Company {
    /// 会社の色（江ノ電は緑、神奈中はオレンジ）
    var color: Color {
        switch self {
        case .enoden: return Color(red: 0.05, green: 0.58, blue: 0.38)
        case .kanachu: return Color(red: 0.93, green: 0.47, blue: 0.08)
        case .sotetsu: return Color(red: 0.05, green: 0.27, blue: 0.62)
        case .odakyu: return Color(red: 0.10, green: 0.55, blue: 0.85)
        }
    }
}

extension Approach {
    /// 急ぐ度合いで色を変える（3分以内は赤、8分以内はオレンジ）
    var urgencyColor: Color {
        guard let m = minutesLeft() else { return .secondary }
        if soon || m <= 3 { return .red }
        if m <= 8 { return .orange }
        return .primary
    }
    var isSoon: Bool { soon || minutesLeft() == 0 }
}

private func hm(_ d: Date?) -> String { d?.formatted(date: .omitted, time: .shortened) ?? "--:--" }

// MARK: - いちばん上の画面

struct ContentView: View {
    @EnvironmentObject var store: TripStore
    @EnvironmentObject var directory: StopDirectory
    @StateObject private var board = BoardModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showAdd = false
    @State private var showDest = false
    @State private var showTrips = false
    @State private var filter: UUID? = nil   // nil = すべて
    @State private var origin: RoutePoint?
    @State private var dest: RoutePoint?
    @State private var focus: RouteFocus = .dest
    private let timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private var shown: [Approach] {
        board.approaches.filter { filter == nil || $0.tripID == filter }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    RouteBoxes(origin: $origin, dest: $dest) { f in
                        focus = f
                        showDest = true
                    }
                    .padding(.top, 8)
                    if store.trips.isEmpty {
                        EmptyTripsCard(onAdd: { showAdd = true }, onDest: { focus = .dest; showDest = true })
                    } else {
                        HStack(spacing: 8) {
                            Button { showTrips = true } label: {
                                Image(systemName: "list.bullet")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 36, height: 36)
                                    .background(Circle().fill(Color(.secondarySystemGroupedBackground)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("登録した区間")
                            if store.trips.count > 1 {
                                TripChips(trips: store.trips, filter: $filter)
                            }
                        }
                        BoardSection(approaches: shown, loading: board.loading)
                        NoticeCard(trips: store.trips, problems: board.problems, filter: filter)
                        UpdatedLine(updatedAt: board.updatedAt, seconds: board.lastSeconds, loading: board.loading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .refreshable { await board.refresh(store.trips) }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showDest) {
                DestinationSearchView(origin: $origin, dest: $dest, focus: focus)
                    .environmentObject(store).environmentObject(directory)
            }
            .sheet(isPresented: $showAdd) { AddTripView().environmentObject(store).environmentObject(directory) }
            .sheet(isPresented: $showTrips) {
                TripsView(board: board).environmentObject(store).environmentObject(directory)
            }
            .task {
                // 停留所のデータは裏で先に読んでおく（使うときに待たないように）
                Task { await BusData.shared.ready() }
                await board.refresh(store.trips)
            }
            .onReceive(timer) { _ in
                guard scenePhase == .active else { return }
                Task { await board.refresh(store.trips) }
            }
            .onChange(of: scenePhase) { _, p in
                if p == .active { Task { await board.refresh(store.trips) } }
            }
            .onChange(of: store.trips) { _, new in
                if let f = filter, !new.contains(where: { $0.id == f }) { filter = nil }
                Task { await board.refresh(new) }
            }
        }
    }
}

/// いちばん上の「出発地」「目的地」のボックス
struct RouteBoxes: View {
    @Binding var origin: RoutePoint?
    @Binding var dest: RoutePoint?
    let open: (RouteFocus) -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 0) {
                box(label: "出発地", point: origin, placeholder: "現在地・場所・バス停", dot: Color.accentColor) { open(.origin) }
                Divider().padding(.leading, 40)
                box(label: "目的地", point: dest, placeholder: "どこへ行く？", dot: Color.red) { open(.dest) }
            }
            Button {
                let o = origin
                origin = dest
                dest = o
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color(.tertiarySystemGroupedBackground)))
            }
            .buttonStyle(.plain)
            .disabled(origin == nil && dest == nil)
            .accessibilityLabel("出発地と目的地を入れ替える")
        }
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }

    private func box(label: String, point: RoutePoint?, placeholder: String, dot: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Circle().fill(dot).frame(width: 10, height: 10).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.caption2).foregroundStyle(.secondary)
                    Text(point?.title ?? placeholder)
                        .font(.body.weight(point == nil ? .regular : .semibold))
                        .foregroundStyle(point == nil ? Color.secondary : Color.primary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 区間で絞り込むボタンの列
struct TripChips: View {
    let trips: [Trip]
    @Binding var filter: UUID?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("すべて", selected: filter == nil) { filter = nil }
                ForEach(trips) { t in
                    chip(t.title, selected: filter == t.id) { filter = t.id }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(Capsule().fill(selected ? Color.accentColor : Color(.secondarySystemGroupedBackground)))
        }
        .buttonStyle(.plain)
    }
}

/// 次のバスを大きく、そのあとを小さく並べる
struct BoardSection: View {
    let approaches: [Approach]
    let loading: Bool

    var body: some View {
        // 1分ごとに「あと何分」を描き直す
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                if let first = approaches.first {
                    NextBusCard(a: first)
                    let rest = Array(approaches.dropFirst().prefix(11))
                    if !rest.isEmpty {
                        Text("このあと")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 6).padding(.leading, 4)
                        VStack(spacing: 0) {
                            ForEach(Array(rest.enumerated()), id: \.element.id) { i, a in
                                if i > 0 { Divider().padding(.leading, 84) }
                                BusRow(a: a)
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                    }
                } else {
                    PlaceholderCard(loading: loading)
                }
            }
        }
    }
}

/// 会社名の小さな札
struct CompanyBadge: View {
    let company: Company
    var body: some View {
        Text(company.label)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(company.color))
    }
}

/// 「あと○分」の数字
struct Countdown: View {
    let a: Approach
    var size: CGFloat

    var body: some View {
        if a.isSoon {
            Text("まもなく来る")
                .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
                .foregroundStyle(.red)
        } else if let m = a.minutesLeft() {
            // 「あと13分で来る」: バスが乗る停留所に来るまでの時間だと分かるように
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("あと")
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                Text("\(m)")
                    .font(.system(size: size, weight: .bold, design: .rounded).monospacedDigit())
                Text("分で来る")
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(a.urgencyColor)
            .accessibilityElement(children: .combine)
        } else {
            Text("—").font(.system(size: size * 0.6, weight: .bold, design: .rounded)).foregroundStyle(.secondary)
        }
    }
}

/// 次に来るバス
struct NextBusCard: View {
    let a: Approach

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                CompanyBadge(company: a.company)
                if let r = a.route { Text(r).font(.subheadline.weight(.semibold)) }
                Spacer()
                if let late = a.delayMinutes, late > 0 {
                    Label("\(late)分遅れ", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.red)
                }
            }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("次のバス").font(.caption).foregroundStyle(.secondary)
                    Text("\(a.destination ?? "?")行き")
                        .font(.title3.weight(.bold))
                        .lineLimit(2).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 8)
                Countdown(a: a, size: 46)
            }
            StopLine(a: a)
            Divider()
            PositionView(a: a)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: 20, style: .continuous)
                .fill(a.company.color).frame(width: 6)
        }
    }
}

/// 乗る停留所 → 降りる停留所 と時刻
struct StopLine: View {
    let a: Approach
    var body: some View {
        HStack(spacing: 10) {
            stop("乗る", a.from, "\(hm(a.departAt))発")
            Image(systemName: "arrow.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
            stop("降りる", a.to, "\(hm(a.arriveAt))着")
            Spacer(minLength: 0)
        }
    }
    private func stop(_ label: String, _ name: String, _ time: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// そのあとのバス（1行）
struct BusRow: View {
    let a: Approach
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Countdown(a: a, size: 26)
                .frame(width: 112, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    CompanyBadge(company: a.company)
                    if let r = a.route { Text(r).font(.caption.weight(.semibold)) }
                    if let late = a.delayMinutes, late > 0 {
                        Text("\(late)分遅れ").font(.caption2.weight(.semibold)).foregroundStyle(.red)
                    }
                }
                Text("\(a.destination ?? "?")行き").font(.headline).lineLimit(1)
                Text("\(a.from) \(hm(a.departAt))発 → \(a.to) \(hm(a.arriveAt))着")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                Text(PositionView.summary(a)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// 今どこにいるか
struct PositionView: View {
    let a: Approach

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "bus.fill").foregroundStyle(a.company.color)
                Text(Self.summary(a)).font(.subheadline)
            }
            // 神奈中: 手前の停留所を線でつないで、バスのいる所を目立たせる
            if let stops = a.nearStops, stops.count > 1 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(Array(stops.enumerated()), id: \.offset) { i, name in
                                StopDot(name: name,
                                        here: a.position == name && a.stopsAway == stops.count - 1 - i,
                                        mine: i == stops.count - 1,
                                        first: i == 0,
                                        color: a.company.color)
                                .id(i)
                            }
                        }
                    }
                    .onAppear { proxy.scrollTo(stops.count - 1, anchor: .trailing) }
                }
            }
        }
    }

    static func summary(_ a: Approach) -> String {
        if a.notDeparted == true {
            if let w = a.waitingAt { return "まだ始発の\(w)を出ていません" }
            return "まだ始発を出ていません"
        }
        if let n = a.stopsAway {
            if n == 0 { return "\(a.from)にもうすぐ着きます" }
            if let p = a.position { return "いま\(p)（あと\(n)停留所）" }
            return "\(a.from)まであと\(n)停留所"
        }
        return "どの停留所にいるかは分かりません"
    }
}

/// 停留所の点と線
struct StopDot: View {
    let name: String
    let here: Bool
    let mine: Bool
    let first: Bool
    let color: Color

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 2)
                    .padding(.leading, first ? 36 : 0)
                if here {
                    Image(systemName: "bus.fill")
                        .font(.caption2).foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(color))
                } else {
                    Circle()
                        .fill(mine ? Color.accentColor : Color(.systemBackground))
                        .overlay(Circle().stroke(mine ? Color.accentColor : Color.secondary.opacity(0.5), lineWidth: 2))
                        .frame(width: 12, height: 12)
                }
            }
            .frame(width: 72, height: 22)
            Text(name)
                .font(.caption2.weight(here || mine ? .bold : .regular))
                .foregroundStyle(here || mine ? Color.primary : Color.secondary)
                .lineLimit(2).multilineTextAlignment(.center)
                .frame(width: 68)
        }
    }
}

/// バスがないとき・読み込み中
struct PlaceholderCard: View {
    let loading: Bool
    var body: some View {
        VStack(spacing: 10) {
            if loading {
                ProgressView()
                Text("読み込み中…").foregroundStyle(.secondary)
            } else {
                Image(systemName: "moon.zzz").font(.largeTitle).foregroundStyle(.secondary)
                Text("いま来るバスは見つかりません").foregroundStyle(.secondary)
                Text("下に引っぱると読み直します").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
}

/// 区間がまだないとき
struct EmptyTripsCard: View {
    let onAdd: () -> Void
    let onDest: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "bus.doubledecker").font(.system(size: 44)).foregroundStyle(Color.accentColor)
            Text("よく乗る区間を登録しましょう").font(.headline)
            Text("江ノ電バスと神奈中バスの「あと何分」を、まとめてここに出します。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(action: onAdd) {
                Label("停留所から区間を追加", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Button(action: onDest) {
                Label("目的地から探す", systemImage: "mappin.and.ellipse").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        .padding(.top, 20)
    }
}

/// 読めなかった区間や、バスのない区間のお知らせ
struct NoticeCard: View {
    let trips: [Trip]
    let problems: [String: String]
    let filter: UUID?

    private var lines: [String] {
        trips.filter { filter == nil || $0.id == filter }.flatMap { t in
            t.companies.compactMap { c in
                problems[BoardModel.key(t, c)].map { "\(t.title)（\(c.label)）: \($0)" }
            }
        }
    }

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines, id: \.self) { l in
                    Label(l, systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemGroupedBackground).opacity(0.6)))
        }
    }
}

/// いつ読んだか
struct UpdatedLine: View {
    let updatedAt: Date?
    let seconds: Double?
    let loading: Bool
    var body: some View {
        HStack(spacing: 6) {
            if loading { ProgressView().controlSize(.mini) }
            if let t = updatedAt {
                Text("\(hm(t)) に更新" + ((!loading && seconds != nil) ? String(format: "（%.1f秒）", seconds!) : "") + "・版 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
            }
            Spacer()
            Text("1分ごとに読み直します")
        }
        .font(.caption2).foregroundStyle(.tertiary)
        .padding(.horizontal, 4)
    }
}

// MARK: - 登録した区間

struct TripsView: View {
    @ObservedObject var board: BoardModel
    @EnvironmentObject var store: TripStore
    @EnvironmentObject var directory: StopDirectory
    @Environment(\.dismiss) private var dismiss
    @State private var showAdd = false
    @State private var showDest = false
    @State private var origin: RoutePoint?
    @State private var dest: RoutePoint?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.trips) { t in
                        TripRow(trip: t)
                            .swipeActions(edge: .leading) {
                                Button { store.flip(t) } label: { Label("入れ替え", systemImage: "arrow.left.arrow.right") }.tint(.blue)
                            }
                            .contextMenu {
                                Button { store.flip(t) } label: { Label("乗る所と降りる所を入れ替える", systemImage: "arrow.left.arrow.right") }
                                Button { store.addReverse(t) } label: { Label("帰り（逆向き）も追加", systemImage: "arrow.uturn.backward") }
                            }
                    }
                    .onDelete { store.remove(at: $0) }
                    .onMove { store.move(from: $0, to: $1) }
                } footer: {
                    if !store.trips.isEmpty {
                        Text("右になぞると入れ替え、左になぞると削除、長押しで帰りの区間を足せます。")
                    }
                }
                Section {
                    Button { showAdd = true } label: { Label("停留所から区間を追加", systemImage: "plus") }
                    Button { showDest = true } label: { Label("目的地から探す", systemImage: "mappin.and.ellipse") }
                }
                Section {
                    NavigationLink { LogView() } label: {
                        Label("記録（ログ）を見る", systemImage: "list.bullet.rectangle")
                    }
                    NavigationLink { DebugView(board: board) } label: {
                        Label("読み取った文字を見る", systemImage: "doc.text.magnifyingglass")
                    }
                } header: {
                    Text("デバッグ")
                } footer: {
                    Text("うまく出ないときの手がかりです。記録はコピーやファイルで送れます。\n\n\(BusData.credit)（CC BY 4.0）。")
                }
            }
            .navigationTitle("登録した区間")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("閉じる") { dismiss() } }
            }
            .sheet(isPresented: $showDest) {
                DestinationSearchView(origin: $origin, dest: $dest, focus: .origin)
                    .environmentObject(store).environmentObject(directory)
            }
            .sheet(isPresented: $showAdd) { AddTripView().environmentObject(store).environmentObject(directory) }
        }
    }
}

struct TripRow: View {
    let trip: Trip
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(trip.from).font(.body.weight(.semibold))
                Image(systemName: "arrow.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                Text(trip.to).font(.body.weight(.semibold))
            }
            HStack(spacing: 6) {
                ForEach(trip.companies) { c in CompanyBadge(company: c) }
                if let d = trip.destination {
                    Text("\(d)まで" + (trip.walkMinutes.map { "・歩いて\($0)分" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct DebugView: View {
    @ObservedObject var board: BoardModel
    @EnvironmentObject var store: TripStore
    var body: some View {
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
