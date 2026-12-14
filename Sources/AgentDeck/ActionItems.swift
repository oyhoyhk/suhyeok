import Foundation

/// The checklist of action items a Claude session's replies leave (decisions, checks, offered next steps), so the user
/// need not scroll back for them. The agent keeps `<dir>/<conversation id>.md` itself, told to by `instruction`;
/// 수혁 shows it, ticks items the user checks, and logs each change it sees with the time it saw it.
enum ActionItems {
    struct Item: Equatable, Hashable { let text: String; let done: Bool }
    struct Event: Codable, Equatable, Hashable {
        enum Kind: String, Codable { case added, done, reopened, removed }
        let at: Date
        let kind: Kind
        let text: String
    }

    static let dir = NSHomeDirectory() + "/.config/suhyeok/actions"
    static func path(_ id: String) -> String { dir + "/\(id).md" }
    private static func logPath(_ id: String) -> String { dir + "/\(id).log" }
    /// The checklist as last logged; the next change is diffed against it.
    private static func seenPath(_ id: String) -> String { dir + "/\(id).seen" }

    /// Appended to the system prompt of Claude sessions 수혁 starts.
    static let instruction = """
        Action items checklist (shown to the user in the 수혁 app):
        - The file is ~/.config/suhyeok/actions/$CLAUDE_CODE_SESSION_ID.md (the variable is set in your Bash tool). Create it and its folder if missing.
        - Before you end a turn whose reply leaves an action item, add one line per item: `- [ ] <short imperative in the user's language>`. An action item is a decision the user must make, something the user should check or do, or a next step you offered that waits for their go-ahead.
        - Keep existing lines and do not add an item that is already there.
        - When an item is done or no longer needed, change its `- [ ]` to `- [x]`. Do not delete lines.
        - Skip the file for replies without action items. There is no need to mention the checklist in replies.
        """

    static func parse(_ text: String) -> [Item] {
        text.split(separator: "\n").compactMap { line in
            let l = line.trimmingCharacters(in: .whitespaces)
            for (mark, done) in [("- [ ] ", false), ("- [x] ", true), ("- [X] ", true)] where l.hasPrefix(mark) {
                let t = l.dropFirst(mark.count).trimmingCharacters(in: .whitespaces)
                return t.isEmpty ? nil : Item(text: t, done: done)
            }
            return nil
        }
    }

    static func read(_ id: String) -> [Item] {
        parse((try? String(contentsOfFile: path(id), encoding: .utf8)) ?? "")
    }

    /// Changes seen so far, oldest first.
    static func history(_ id: String) -> [Event] {
        guard let text = try? String(contentsOfFile: logPath(id), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? decoder.decode(Event.self, from: Data($0.utf8)) }
    }

    /// Finished items, most recently finished first by the history; ones the history never saw finish go last,
    /// later lines first.
    static func recentlyDone(_ items: [Item], history: [Event]) -> [Item] {
        var finished: [String: Date] = [:]
        for e in history where e.kind == .done { finished[e.text] = max(finished[e.text] ?? e.at, e.at) }
        return items.enumerated().filter(\.element.done).sorted { a, b in
            switch (finished[a.element.text], finished[b.element.text]) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset > b.offset
            }
        }.map(\.element)
    }

    /// Flips the first item with this text (the user checked it in 수혁) and logs the change.
    static func toggle(_ id: String, text: String) {
        guard let file = try? String(contentsOfFile: path(id), encoding: .utf8) else { return }
        var lines = file.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { parse($0).first?.text == text }), let item = parse(lines[i]).first else { return }
        let indent = lines[i].prefix { $0 == " " || $0 == "\t" }
        lines[i] = indent + (item.done ? "- [ ] " : "- [x] ") + item.text
        try? lines.joined(separator: "\n").write(toFile: path(id), atomically: true, encoding: .utf8)
        record(id)
    }

    /// Logs what changed in the checklist since it was last logged.
    static func record(_ id: String, at now: Date = Date()) {
        // The watcher and a click in the panel can record at once; one at a time keeps the log free of repeats.
        lock.lock(); defer { lock.unlock() }
        let new = read(id)
        let old = parse((try? String(contentsOfFile: seenPath(id), encoding: .utf8)) ?? "")
        let events = diff(old: old, new: new, at: now)
        guard !events.isEmpty else { return }
        let lines = events.compactMap { (try? encoder.encode($0)).flatMap { String(data: $0, encoding: .utf8) } }
        if let h = FileHandle(forWritingAtPath: logPath(id)) {
            h.seekToEndOfFile()
            h.write(Data((lines.joined(separator: "\n") + "\n").utf8))
            try? h.close()
        } else {
            try? (lines.joined(separator: "\n") + "\n").write(toFile: logPath(id), atomically: true, encoding: .utf8)
        }
        try? FileManager.default.removeItem(atPath: seenPath(id))
        try? FileManager.default.copyItem(atPath: path(id), toPath: seenPath(id))
    }

    /// Items are matched by text: an edited line shows as one removed and one added.
    static func diff(old: [Item], new: [Item], at now: Date) -> [Event] {
        let before = Dictionary(old.map { ($0.text, $0.done) }, uniquingKeysWith: { a, _ in a })
        let after = Dictionary(new.map { ($0.text, $0.done) }, uniquingKeysWith: { a, _ in a })
        var out: [Event] = []
        for item in new where !out.contains(where: { $0.text == item.text }) {
            switch before[item.text] {
            case nil: out.append(Event(at: now, kind: item.done ? .done : .added, text: item.text))
            case let was? where was != item.done: out.append(Event(at: now, kind: item.done ? .done : .reopened, text: item.text))
            default: break
            }
        }
        for item in old where after[item.text] == nil && !out.contains(where: { $0.text == item.text }) {
            out.append(Event(at: now, kind: .removed, text: item.text))
        }
        return out
    }

    /// Logs changes to every checklist while 수혁 runs, so the history has times even for sessions not on screen.
    static func watch() {
        Task.detached(priority: .utility) {
            var stamps: [String: Date] = [:]
            while true {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
                for name in names where name.hasSuffix(".md") {
                    let id = String(name.dropLast(3))
                    let m = (try? FileManager.default.attributesOfItem(atPath: path(id)))?[.modificationDate] as? Date
                    guard let m, stamps[id] != m else { continue }
                    stamps[id] = m
                    record(id)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private static let lock = NSLock()
    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}
