import SwiftUI
import Foundation
import os

/// アプリの中に残す記録（ログ）。画面で見たり、ファイルで送ったりできる
@MainActor
final class AppLog: ObservableObject {
    static let shared = AppLog()

    struct Line: Identifiable, Hashable {
        let id = UUID()
        let at: Date
        let tag: String
        let text: String
    }

    @Published private(set) var lines: [Line] = []
    private let maxLines = 2000
    private let logger = Logger(subsystem: "busnavi", category: "app")
    private let fileURL: URL = {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("log.txt")
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "MM/dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        // 前回までの記録を読み込む（最後の分だけ）
        if let s = try? String(contentsOf: fileURL, encoding: .utf8) {
            let old = s.split(separator: "\n").suffix(maxLines / 2)
            lines = old.map { Line(at: .distantPast, tag: "前回", text: String($0)) }
        }
        add("起動", "バージョン \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")（\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")）")
    }

    func add(_ tag: String, _ text: String) {
        let l = Line(at: Date(), tag: tag, text: text)
        lines.append(l)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        logger.info("[\(tag, privacy: .public)] \(text, privacy: .public)")
        appendToFile(format(l))
    }

    func format(_ l: Line) -> String {
        l.at == .distantPast ? l.text : "\(Self.stamp.string(from: l.at)) [\(l.tag)] \(l.text)"
    }

    var allText: String { lines.map(format).joined(separator: "\n") }

    /// 送る用のファイル
    func exportFile() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("busnavi-log.txt")
        try? allText.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func clear() {
        lines = []
        try? FileManager.default.removeItem(at: fileURL)
        add("記録", "消しました")
    }

    private var pending = ""
    private var flushScheduled = false
    private func appendToFile(_ s: String) {
        pending += s + "\n"
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self.flush()
        }
    }
    private func flush() {
        flushScheduled = false
        let data = Data(pending.utf8)
        pending = ""
        if let h = try? FileHandle(forWritingTo: fileURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: fileURL)
        }
        // 大きくなりすぎたら後ろ半分だけ残す
        if let size = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int, size > 1_000_000,
           let s = try? String(contentsOf: fileURL, encoding: .utf8) {
            try? s.split(separator: "\n").suffix(maxLines).joined(separator: "\n").appending("\n").write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }
}

/// どこからでも1行で書けるように
@MainActor func writeLog(_ tag: String, _ text: String) { AppLog.shared.add(tag, text) }

/// 記録を見る画面
struct LogView: View {
    @ObservedObject private var appLog = AppLog.shared
    @State private var filter = ""
    @State private var copied = false

    private var shown: [AppLog.Line] {
        let all = appLog.lines.reversed()
        if filter.isEmpty { return Array(all) }
        return all.filter { $0.text.localizedCaseInsensitiveContains(filter) || $0.tag.contains(filter) }
    }

    var body: some View {
        List {
            ForEach(shown) { l in
                VStack(alignment: .leading, spacing: 2) {
                    if l.at != .distantPast {
                        HStack(spacing: 6) {
                            Text(l.tag).font(.caption2.weight(.bold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                            Text(l.at.formatted(date: .omitted, time: .standard)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Text(l.text).font(.caption.monospaced()).textSelection(.enabled)
                        .foregroundStyle(l.at == .distantPast ? .secondary : .primary)
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $filter, prompt: "絞り込む")
        .navigationTitle("記録")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = appLog.allText
                    copied = true
                    writeLog("記録", "コピーしました（\(appLog.lines.count)行）")
                } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                ShareLink(item: appLog.exportFile()) { Image(systemName: "square.and.arrow.up") }
            }
            ToolbarItem(placement: .bottomBar) {
                Button("記録を消す", role: .destructive) { appLog.clear() }.font(.footnote)
            }
        }
    }
}
