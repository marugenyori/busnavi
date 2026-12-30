import Foundation

/// 公式ページの文字から、バスごとの「あと何分」を取り出す
enum ApproachParser {

    static let kanachuMarkers = ["早い順", "最終更新", "ありません", "見つかりません"]
    static let enodenMarkers = ["予定時刻", "見つかりませんでした", "ありません"]

    // MARK: - 神奈中バスロケ
    // 例:
    //   早い順 1 / 系統 船11 / 行き先 上之 / 所要時分 1分 （通常）
    //   ○○にあと1分で到着 運行中 （5分遅れ）
    //   △△駅を11:59発予定 (発車から11分)
    //   ○○ （11:53着予定）
    static func parseKanachu(_ raw: String, html: String? = nil, trip: Trip, now: Date = Date()) -> [Approach] {
        let text = normalize(raw)
        let chunks = split(text, by: #"早い順\s*\d+"#)
        guard chunks.count > 1 else { return [] }
        // HTMLも同じく「早い順」で区切る（バスの絵がどの停留所にあるかを見るため）
        var htmlBlocks: [String] = []
        if let html {
            let parts = html.components(separatedBy: "早い順")
            if parts.count == chunks.count { htmlBlocks = Array(parts.dropFirst()) }
        }
        var out: [Approach] = []
        var pending: [(index: Int, m: Markers)] = []
        for (bi, chunk) in chunks.dropFirst().enumerated() {
            var a = Approach(company: .kanachu, tripID: trip.id, from: trip.from, to: trip.to)
            a.route = first(#"系統\s+(\S+)"#, in: chunk)
            a.destination = first(#"行き先\s+([^\n\t]+)"#, in: chunk)?.trimmingCharacters(in: .whitespaces)
            let ride = first(#"所要時分\s*(\d+)分"#, in: chunk).flatMap(Int.init)
            a.delayMinutes = first(#"\((\d+)分遅れ\)"#, in: chunk).flatMap(Int.init)
            a.soon = chunk.contains("まもなく")

            // 乗る停留所の「着予定」時刻
            let lines = chunk.components(separatedBy: .newlines)
            let etaLines = lines.filter { $0.contains("着予定") }
            let mine = etaLines.first { squash($0).hasPrefix(squash(trip.from)) } ?? etaLines.last
            if let l = mine, let hm = first(#"(\d{1,2}:\d{2})着予定"#, in: l) {
                a.departAt = time(hm, now: now)
            }
            if let d = a.departAt, let r = ride { a.arriveAt = d.addingTimeInterval(Double(r) * 60) }

            if let n = first(#"あと(\d+)分で到着"#, in: chunk).flatMap(Int.init) {
                a.minutes = n
            } else if let d = a.departAt {
                a.minutes = max(0, Int((d.timeIntervalSince(now) / 60).rounded(.up)))
            }
            if a.soon { a.minutes = 0 }

            if let dep = first(#"(\S+を\d{1,2}:\d{2}発予定)"#, in: chunk) {
                a.note = dep
                // 始発をまだ出ていない
                a.notDeparted = true
                a.waitingAt = first(#"(\S+)を\d{1,2}:\d{2}発予定"#, in: chunk)
            }

            // 乗る停留所の手前の停留所（ページに4つ出る）
            var names: [String] = []
            if let l = mine, let mi = lines.lastIndex(of: l) {
                let stops = kanachuStops(lines: lines, boardIndex: mi)
                let boardName = l.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespaces) ?? trip.from
                if !stops.isEmpty {
                    names = stops + [boardName]
                    a.nearStops = names
                }
            }
            // 「バスルートを表示」のリンク（通る停留所の一覧）
            let blockHTML = bi < htmlBlocks.count ? htmlBlocks[bi] : (html ?? "")
            if let link = first(#"(displayrouteinfo\?[^"'\s>]+)"#, in: blockHTML) {
                a.routeLink = "https://real.kanachu.jp/pc/" + link.replacingOccurrences(of: "&amp;", with: "&")
            }
            if bi < htmlBlocks.count, !names.isEmpty, let m = markers(in: htmlBlocks[bi], names: names) {
                pending.append((out.count, m))
            }
            if a.departAt != nil || a.minutes != nil {
                out.append(a)
            } else if let last = pending.last, last.index == out.count {
                pending.removeLast()
            }
        }
        // どのバスの欄にも必ずある印（枠の飾りなど）は除き、残った印の近くの停留所をバスの位置とする
        if pending.count >= 2 {
            var structural = Set(pending[0].m.uniqueKeys)
            for p in pending.dropFirst() { structural.formIntersection(p.m.uniqueKeys) }
            for p in pending where out[p.index].notDeparted != true {
                if let idx = p.m.busIndex(excluding: structural), let names = out[p.index].nearStops {
                    out[p.index].position = names[idx]
                    out[p.index].stopsAway = names.count - 1 - idx
                }
            }
        }
        return out
    }

    // MARK: - 江ノ電バスナビ
    // 例:
    //   船05 詳細 / △△駅 行き / 所要時間: 18 分
    //   発 ○○ / 予定時刻 11:59 発車予測 12:04
    //   着 △△駅 / 予定時刻 12:18 到着予測 12:22
    //   約 11 分で発車します
    static func parseEnoden(_ raw: String, trip: Trip, company: Company = .enoden, now: Date = Date()) -> [Approach] {
        let text = normalize(raw)
        let parts = text.components(separatedBy: "詳細")
        guard parts.count > 1 else { return [] }
        let goalKey = nameKey(trip.goal.naviName(company) ?? trip.to)
        var out: [Approach] = []
        let timeRe = #"予定時刻\s*(\d{1,2}:\d{2})(?:\s*(?:発車|到着)予測\s*(\d{1,2}:\d{2}))?"#
        for i in 1..<parts.count {
            let body = parts[i]
            guard body.contains("予定時刻") else { continue }
            // 降りる停留所の名前が「着」の欄にないバスは、この区間を走らないので外す
            let flat = nameKey(body)
            // 「乗り換え：あり」は乗り換えが要る行き方なので外す（直通だけを出す）
            if flat.contains("乗り換え:あり") || flat.contains("乗換:あり") || flat.contains("乗り換え：あり") { continue }
            guard let goalAt = flat.range(of: "着" + goalKey) ?? flat.range(of: goalKey, options: .backwards) else { continue }
            var a = Approach(company: company, tripID: trip.id, from: trip.from, to: trip.to)
            let prevLines = parts[i - 1].components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            a.route = prevLines.last?.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.map(String.init)
            // 「14 個前の停留所を通過」はそのバスの表の直前にある
            let prev = parts[i - 1]
            let tail = prev.range(of: "予定時刻", options: .backwards).map { String(prev[$0.upperBound...]) } ?? prev
            if let n = all(#"([0-9]+|\*)\s*個前の停留所を通過"#, in: tail).last?.first {
                if n == "*" { a.notDeparted = true } else { a.stopsAway = Int(n) }
            }
            a.destination = first(#"(\S+)\s*行き"#, in: body)

            let times = all(timeRe, in: body)
            if let dep = times.first {
                let sched = time(dep[0], now: now)
                let pred = dep.count > 1 && !dep[1].isEmpty ? time(dep[1], now: now) : nil
                a.departAt = pred ?? sched
                if let s = sched, let p = pred {
                    let late = Int((p.timeIntervalSince(s) / 60).rounded())
                    if late > 0 { a.delayMinutes = late }
                }
            }
            // 着く時刻は、降りる停留所の名前より後ろの「予定時刻」から読む
            let afterGoal = String(flat[goalAt.upperBound...])
            if let arr = all(#"予定時刻(\d{1,2}:\d{2})(?:到着予測(\d{1,2}:\d{2}))?"#, in: afterGoal).first {
                a.arriveAt = (arr.count > 1 && !arr[1].isEmpty ? time(arr[1], now: now) : nil) ?? time(arr[0], now: now)
            }
            a.soon = body.contains("まもなく")
            if let n = first(#"約\s*(\d+)\s*分で発車"#, in: body).flatMap(Int.init) {
                a.minutes = n
            } else if let d = a.departAt {
                a.minutes = max(0, Int((d.timeIntervalSince(now) / 60).rounded(.up)))
            }
            if a.soon { a.minutes = 0 }
            out.append(a)
        }
        return out
    }

    /// 空白をなくし、ヶ・ケなどの違いをそろえる（名前を比べるため）
    static func nameKey(_ s: String) -> String {
        normalize(s)
            .replacingOccurrences(of: "ヶ", with: "ケ").replacingOccurrences(of: "ヵ", with: "カ")
            .components(separatedBy: .whitespacesAndNewlines).joined()
    }

    // MARK: - 神奈中: バスの位置

    static let notStopWords = ["到着", "発予定", "まもなく", "最終更新", "発車", "遅れ", "運行中", "接近情報", "予定通り", "正確な情報"]

    /// 着予定の行の手前にある停留所名を拾う（最大6つ）
    static func kanachuStops(lines: [String], boardIndex: Int) -> [String] {
        var stops: [String] = []
        var i = boardIndex - 1
        while i >= 0, stops.count < 6 {
            let l = lines[i].trimmingCharacters(in: .whitespaces)
            if l.isEmpty { i -= 1; continue }
            if notStopWords.contains(where: { l.contains($0) }) || l.count > 20 { break }
            stops.insert(l, at: 0)
            i -= 1
        }
        return stops
    }

    /// 1台ぶんの欄の中の、画像やclassの出てくる場所
    struct Markers {
        var positions: [Int]                              // 停留所名の場所
        var tokens: [(key: String, pos: Int, isSrc: Bool)]

        /// この欄で1回だけ出てくる印
        var uniqueKeys: Set<String> {
            var count: [String: Int] = [:]
            for t in tokens { count[t.key, default: 0] += 1 }
            return Set(count.filter { $0.value == 1 }.keys)
        }

        func busIndex(excluding structural: Set<String>) -> Int? {
            let keys = uniqueKeys.subtracting(structural)
            let cands = tokens.filter { keys.contains($0.key) }
            guard !cands.isEmpty else { return nil }
            func nearest(_ p: Int) -> Int {
                positions.enumerated().min { abs($0.element - p) < abs($1.element - p) }!.offset
            }
            let hint = ["bus", "now", "current", "here", "active", "pos", "sel", "hilite", "high", "mark"]
            let srcs = cands.filter { $0.isSrc }
            let hinted = cands.filter { t in hint.contains { t.key.lowercased().contains($0) } }
            for group in [srcs, hinted, cands] where !group.isEmpty {
                let idxs = Set(group.map { nearest($0.pos) })
                if idxs.count == 1 { return idxs.first }
            }
            return nil
        }
    }

    static func markers(in block: String, names: [String]) -> Markers? {
        let ns = block as NSString
        var cursor = ns.range(of: "最終更新").location
        if cursor == NSNotFound { cursor = 0 }
        var positions: [Int] = []
        for n in names {
            let r = ns.range(of: n, options: [], range: NSRange(location: cursor, length: ns.length - cursor))
            guard r.location != NSNotFound else { return nil }
            positions.append(r.location)
            cursor = r.location + r.length
        }
        guard let firstPos = positions.first, let lastPos = positions.last else { return nil }
        let start = max(0, firstPos - 400)
        let end = min(ns.length, lastPos + 300)
        let region = ns.substring(with: NSRange(location: start, length: end - start))
        guard let re = try? NSRegularExpression(pattern: #"(class|src)\s*=\s*["']([^"']+)["']"#, options: [.caseInsensitive]) else { return nil }
        var tokens: [(key: String, pos: Int, isSrc: Bool)] = []
        let rns = region as NSString
        for m in re.matches(in: region, range: NSRange(location: 0, length: rns.length)) {
            let kind = rns.substring(with: m.range(at: 1)).lowercased()
            let val = rns.substring(with: m.range(at: 2))
            let pos = start + m.range.location
            if kind == "src" {
                let file = val.split(separator: "/").last.map(String.init) ?? val
                tokens.append(("s:" + file, pos, true))
            } else {
                for c in val.split(whereSeparator: { $0.isWhitespace }) {
                    tokens.append(("c:" + c, pos, false))
                }
            }
        }
        return Markers(positions: positions, tokens: tokens)
    }

    // MARK: - 下ごしらえ

    /// 全角の英数字・記号を半角に、全角スペースを半角に（カタカナはそのまま）
    static func normalize(_ s: String) -> String {
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if (0xFF01...0xFF5E).contains(u.value), let h = Unicode.Scalar(u.value - 0xFEE0) {
                scalars.append(h)
            } else if u.value == 0x3000 {
                scalars.append(" ")
            } else {
                scalars.append(u)
            }
        }
        return String(scalars)
    }

    static func squash(_ s: String) -> String {
        s.filter { !$0.isWhitespace }
    }

    static func split(_ s: String, by pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [s] }
        let ns = s as NSString
        var result: [String] = []
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            result.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            last = m.range.location + m.range.length
        }
        result.append(ns.substring(from: last))
        return result
    }

    static func first(_ pattern: String, in s: String) -> String? {
        all(pattern, in: s).first?.first
    }

    /// すべての一致について、各グループの文字列（無いグループは空文字）
    static func all(_ pattern: String, in s: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (1..<max(m.numberOfRanges, 2)).map { i in
                i < m.numberOfRanges && m.range(at: i).location != NSNotFound ? ns.substring(with: m.range(at: i)) : ""
            }
        }
    }

    /// "12:04" を今日（日本時間）の時刻に。日付をまたぐときは前後にずらす
    static func time(_ hm: String, now: Date) -> Date? {
        let p = hm.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        var c = cal.dateComponents([.year, .month, .day], from: now)
        c.hour = p[0] % 24; c.minute = p[1]
        guard var d = cal.date(from: c) else { return nil }
        if d.timeIntervalSince(now) < -12 * 3600 { d = d.addingTimeInterval(86400) }
        if d.timeIntervalSince(now) > 12 * 3600 { d = d.addingTimeInterval(-86400) }
        return d
    }
}
