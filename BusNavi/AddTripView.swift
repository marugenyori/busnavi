import SwiftUI
import UIKit

/// 区間を追加: 乗る停留所と降りる停留所を、名前の1文字目から候補を出して選ぶ
struct AddTripView: View {
    @EnvironmentObject var store: TripStore
    @EnvironmentObject var directory: StopDirectory
    @Environment(\.dismiss) private var dismiss

    enum Field { case start, goal }
    @State private var active: Field = .start
    @State private var startText = ""
    @State private var goalText = ""
    @State private var start: StopRef?
    @State private var goal: StopRef?
    @State private var check: [Company: String] = [:]
    @State private var checking = false

    private var query: String { active == .start ? startText : goalText }
    private var candidates: [StopDirectory.Entry] { directory.search(query) }
    private var trip: Trip? {
        guard let s = start, let g = goal, s != g else { return nil }
        return Trip(start: s, goal: g)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(title: "乗る", text: $startText, picked: start, field: .start)
                    row(title: "降りる", text: $goalText, picked: goal, field: .goal)
                    if start != nil || goal != nil {
                        Button {
                            let s0 = start, t0 = startText
                            start = goal; startText = goalText
                            goal = s0; goalText = t0
                            check = [:]
                            Task { await runCheck() }
                        } label: { Label("乗る所と降りる所を入れ替える", systemImage: "arrow.up.arrow.down") }
                    }
                }

                if !query.isEmpty { candidateSection }
                if let t = trip { checkSection(t) }
                directorySection
            }
            .navigationTitle("区間を追加")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("やめる") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("登録") {
                        if let t = trip { store.add(t) }
                        dismiss()
                    }
                    .disabled(trip == nil || trip?.companies.isEmpty == true)
                }
            }
            .task {
                if directory.needsBuild { await directory.build() }
            }
        }
    }

    private var candidateSection: some View {
        let list: [StopDirectory.Entry] = candidates
        return Section(active == .start ? "乗る停留所の候補" : "降りる停留所の候補") {
            if list.isEmpty {
                Text("見つかりません").foregroundStyle(.secondary)
            }
            ForEach(list, id: \.stop.id) { (e: StopDirectory.Entry) in
                CandidateRow(stop: e.stop) { pick(e.stop) }
            }
        }
    }

    private func checkSection(_ t: Trip) -> some View {
        Section("この区間のバス") {
            if t.companies.isEmpty {
                Text("この2つを両方通る会社が見つかりません").foregroundStyle(.secondary)
            }
            ForEach(t.companies) { (c: Company) in
                HStack {
                    Text(c.label)
                    Spacer()
                    Text(check[c] ?? (checking ? "確かめています…" : "—")).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var directorySection: some View {
        if directory.building || directory.message != nil {
            Section {
                HStack {
                    if directory.building { ProgressView() }
                    Text(directory.message ?? "").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if !directory.building {
            Section {
                Button(directory.builtAt == nil ? "停留所の一覧を準備する" : "停留所の一覧を取り直す") {
                    Task { await directory.build() }
                }
                .font(.caption)
            }
        }
    }

    @ViewBuilder
    private func row(title: String, text: Binding<String>, picked: StopRef?, field: Field) -> some View {
        HStack {
            Text(title).frame(width: 52, alignment: .leading).foregroundStyle(.secondary)
            StopTextField(text: text, placeholder: "停留所名（ひらがなでも）", isActive: active == field) {
                active = field
            }
            .frame(height: 34)
            if picked != nil {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .onChange(of: text.wrappedValue) { _, new in
            // 入力が選んだ名前と変わったら、選び直し
            if field == .start, let s = start, new != s.name { start = nil; check = [:] }
            if field == .goal, let g = goal, new != g.name { goal = nil; check = [:] }
            active = field
        }
    }

    private func pick(_ s: StopRef) {
        if active == .start {
            start = s; startText = s.name
            if goal == nil { active = .goal }
        } else {
            goal = s; goalText = s.name
        }
        check = [:]
        Task { await runCheck() }
    }

    /// 選んだ区間を、それぞれの会社のページで1回だけ確かめる
    private func runCheck() async {
        guard let t = trip else { return }
        checking = true
        defer { checking = false }
        await withTaskGroup(of: (Company, String).self) { group in
            for c in t.companies {
                guard let url = t.url(for: c) else { continue }
                group.addTask { @MainActor in
                    do {
                        let found: [Approach]
                        let text: String
                        if c == .kanachu {
                            let r = try await HTMLText.fetch(url)
                            text = r.text
                            found = ApproachParser.parseKanachu(r.text, html: r.html, trip: t)
                        } else {
                            text = try await PageTextFetcher().fetchText(url, markers: ApproachParser.enodenMarkers)
                            found = ApproachParser.parseEnoden(text, trip: t, company: c)
                        }
                        if !found.isEmpty { return (c, "走っています（\(found.count)台）") }
                        if text.contains("見つかりません") || text.contains("エラー") { return (c, "この区間のバスはありません") }
                        return (c, "いま来るバスはありません")
                    } catch {
                        return (c, "確かめられませんでした")
                    }
                }
            }
            for await (c, msg) in group { check[c] = msg }
        }
    }
}

struct CandidateRow: View {
    let stop: StopRef
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Text(stop.name).foregroundStyle(.primary)
                if let a = stop.area { Text(a).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(stop.companies.map(\.label).joined(separator: "・"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// 日本語の変換中（確定前）の文字でも、打つたびに知らせてくれる入力欄
struct StopTextField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isActive: Bool
    var focusOnAppear: Bool = false
    var onFocus: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.placeholder = placeholder
        f.clearButtonMode = .whileEditing
        f.returnKeyType = .done
        f.autocorrectionType = .no
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        if focusOnAppear {
            // シートが出きってからキーボードを出す
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { f.becomeFirstResponder() }
        }
        return f
    }
    func updateUIView(_ f: UITextField, context: Context) {
        // 変換中は上書きしない
        if f.markedTextRange == nil, f.text != text { f.text = text }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: StopTextField
        init(_ p: StopTextField) { parent = p }
        @objc func changed(_ f: UITextField) { parent.text = f.text ?? "" }
        func textFieldDidBeginEditing(_ f: UITextField) { parent.onFocus() }
        func textFieldShouldReturn(_ f: UITextField) -> Bool { f.resignFirstResponder(); return true }
    }
}
