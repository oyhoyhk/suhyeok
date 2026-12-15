import Foundation
import SQLite3

/// Antigravity CLI (`agy`) sessions. A running CLI holds presence/<conversation id>.lock open; the summary table
/// has title, folder, run status and parent; each conversation's steps sit in their own SQLite file as protobuf.
/// The step fields were read off agy 1.4.12 (no published schema): if an update moves them, the texts go empty
/// but the session stays listed.
enum AntigravitySource {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.path + "/.gemini/antigravity-cli"
    static let summariesPath = dir + "/conversation_summaries.db"
    static func conversationPath(_ id: String) -> String { dir + "/conversations/\(id).db" }
    /// JSON lines log agy 1.5 writes next to the step database: per-step times and token counts, which the
    /// step database does not keep in a known field. Missing before 1.5.
    static func logPath(_ id: String) -> String { dir + "/brain/\(id)/.system_generated/logs/transcript.jsonl" }

    struct Summary { let id: String, title: String, cwd: String, status: String, parent: String, updated: Date? }

    static func load() -> [AgentSession] {
        let procs = SessionTree.antigravityProcesses()
        let rows = procs.locks.isEmpty ? [:]
            : Dictionary(summaries().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return procs.locks.map { id, pid in session(id: id, pid: pid, summary: rows[id]) }
            + procs.unlocked.compactMap(newChat)
    }

    /// A CLI on 수혁's own terminal that has no conversation yet (agy 1.5.31 starts it, and its lock, with the first
    /// message): listed from the process so it shows up as soon as it starts, like a Claude session does. Its
    /// character is pinned to the terminal, so it stays when the conversation's own session replaces this one.
    /// While the folder trust check is up, the terminal's startup menu handles it, as before.
    private static func newChat(pid: Int32) -> AgentSession? {
        guard let hosted = ClaudeSource.hostedName(pid: pid), HostedMenu.read(hosted) == nil else { return nil }
        return AgentSession(
            id: "antigravity-pid-\(pid)",
            agent: .antigravity,
            name: String(localized: "새 대화"),
            cwd: SessionTree.processCwd(pid) ?? "",
            status: .idle,
            startedAt: SessionTree.processStart(pid),
            updatedAt: SessionTree.processStart(pid),
            lastUser: nil,
            lastAssistant: nil,
            estimated: false,
            pid: pid,
            hostedName: hosted
        )
    }

    /// A running CLI with a conversation. agy 1.4.12 held the lock before the first message, with no summary row yet.
    private static func session(id: String, pid: Int32, summary s: Summary?) -> AgentSession {
        let path = conversationPath(id)
        let turn = lastTurn(path: path)
        let hosted = ClaudeSource.hostedName(pid: pid)
        let title = s?.title ?? ""
        return AgentSession(
            id: "antigravity-\(id)",
            agent: .antigravity,
            // agy leaves most titles empty (1.5.31): the first request names the session instead of the id.
            name: oneLine(title.isEmpty ? firstUser(path: path) ?? String(localized: "새 대화") : title, limit: 60),
            // workspace_uris can be empty (a `-i` start in a folder, agy 1.4.12); the process still runs in the folder.
            cwd: s?.cwd.isEmpty == false ? s!.cwd : SessionTree.processCwd(pid) ?? "",
            status: status(summary: s, hosted: hosted),
            startedAt: SessionTree.processStart(pid),
            updatedAt: s?.updated ?? SessionTree.processStart(pid),
            lastUser: turn.user,
            lastAssistant: turn.assistant,
            estimated: false,
            pid: pid,
            action: turn.action,
            transcriptPath: path,
            hostedName: hosted,
            conversationId: id,
            parentId: s.flatMap { $0.parent.isEmpty ? nil : "antigravity-\($0.parent)" }
        )
    }

    /// A permission prompt or question is still RUNNING in the summary table: on 수혁's own terminals the menu on
    /// screen tells them apart.
    private static func status(summary s: Summary?, hosted: String?) -> SessionStatus {
        let running = s?.status == "CASCADE_RUN_STATUS_RUNNING"
        if running || s == nil, let hosted, HostedMenu.read(hosted) != nil { return .waiting }
        return running ? .busy : .idle
    }

    /// The first thing the user asked in the conversation, if it has started.
    static func firstUser(path: String) -> String? {
        var text: String?
        query(path, "SELECT step_payload FROM steps WHERE step_type = 14 ORDER BY idx LIMIT 1") { stmt in
            text = Proto.strings(blob(stmt, 0), [19, 2]).first
        }
        return text.map { oneLine($0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// "Gemini 4 Neon (High)" -> ("Gemini 4 Neon", "high"); a name without a parenthesised effort is kept whole.
    static func splitModel(_ name: String) -> (model: String, effort: String?) {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return (name, nil) }
        let effort = name[name.index(after: open)..<name.index(before: name.endIndex)]
        return (name[..<open].trimmingCharacters(in: .whitespaces), effort.lowercased())
    }

    /// Newest first.
    static func summaries(limit: Int = 200) -> [Summary] {
        var out: [Summary] = []
        query(summariesPath, """
            SELECT conversation_id, title, workspace_uris, status, parent_conversation_id, last_modified_time
            FROM conversation_summaries WHERE killed = 0 ORDER BY last_modified_time DESC LIMIT \(limit)
            """) { stmt in
            func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            // workspace_uris: ["file:///path"]
            let uris = (try? JSONSerialization.jsonObject(with: Data(col(2).utf8))) as? [String]
            out.append(Summary(id: col(0), title: col(1), cwd: uris?.first.flatMap { URL(string: $0)?.path } ?? "",
                               status: col(3), parent: col(4), updated: date(col(5))))
        }
        return out
    }

    /// "2026-10-31 06:03:33.726135+00:00" (always UTC); the fraction is dropped.
    private static func date(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: String(s.prefix(19)))
    }

    private static var cache: [String: (stamp: [Date?], entries: [(ChatItem.Role, String)])] = [:]
    private static let lock = NSLock()

    /// The conversation as chat entries, oldest first. Parsed again only when the database or its WAL changed.
    static func entries(path: String) -> [(ChatItem.Role, String)] {
        let stamp = [path, path + "-wal"].map { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }
        lock.lock(); defer { lock.unlock() }
        if let c = cache[path], c.stamp == stamp { return c.entries }
        let out = parse(path: path)
        cache[path] = (stamp, out)
        return out
    }

    private static func parse(path: String) -> [(ChatItem.Role, String)] {
        var out: [(ChatItem.Role, String)] = []
        steps(path: path, newestFirst: false, limit: 2000) { type, payload in
            switch type {
            case 14:
                if let t = Proto.strings(payload, [19, 2]).first { out.append((.me, t)) }
            case 15:
                for t in Proto.strings(payload, [20, 1]) where !t.isEmpty { out.append((.agent, t)) }
                for call in Proto.messages(payload, [20, 7]) { out.append((.tool, action(call).detail)) }
            default:
                // Tool results (run_command, read_file, …) share this field.
                if let t = Proto.strings(payload, [140, 2, 1]).first { out.append((.result, TranscriptRenderer.clip(t))) }
            }
        }
        return out
    }

    /// The model the conversation last ran with, as `agy --model` takes it ("Gemini 3.8 Flash (High)").
    static func model(path: String) -> String? {
        var model: String?
        query(path, "SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 1") { stmt in
            model = Proto.strings(blob(stmt, 0), [1, 21]).first
        }
        return model
    }

    private static func lastTurn(path: String) -> (user: String?, assistant: String?, action: AgentAction?) {
        var user: String?, assistant: String?, action: AgentAction?, sawStep = false
        steps(path: path, newestFirst: true, limit: 200) { type, payload in
            if type == 14, user == nil { user = Proto.strings(payload, [19, 2]).first.map { oneLine($0) } }
            if type == 15 {
                let text = Proto.strings(payload, [20, 1]).first { !$0.isEmpty }
                if assistant == nil, let text { assistant = oneLine(text) }
                if !sawStep {
                    if let call = Proto.messages(payload, [20, 7]).last { action = self.action(call) }
                    else if text != nil { action = AgentAction(kind: .replying, detail: String(localized: "답변 작성 중")) }
                    else { action = AgentAction(kind: .thinking, detail: String(localized: "생각하는 중")) }
                }
                sawStep = true
            }
        }
        return (user, assistant, action)
    }

    /// A tool call: name in field 2, JSON arguments in field 3.
    private static func action(_ call: ArraySlice<UInt8>) -> AgentAction {
        let args = Proto.strings(call, [3]).first ?? ""
        let input = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any]
        return AgentAction.tool(Proto.strings(call, [2]).first ?? "", input: input ?? ["cmd": args])
    }

    private static func steps(path: String, newestFirst: Bool, limit: Int, _ each: (Int, ArraySlice<UInt8>) -> Void) {
        query(path, "SELECT step_type, step_payload FROM steps ORDER BY idx \(newestFirst ? "DESC" : "ASC") LIMIT \(limit)") { stmt in
            each(Int(sqlite3_column_int(stmt, 0)), blob(stmt, 1))
        }
    }

    private static func blob(_ stmt: OpaquePointer?, _ i: Int32) -> ArraySlice<UInt8> {
        guard let p = sqlite3_column_blob(stmt, i) else { return [] }
        return ArraySlice(UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, i))))
    }

    private static func query(_ path: String, _ sql: String, _ row: (OpaquePointer?) -> Void) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        var db: OpaquePointer?
        // These are WAL databases. agy removes -wal and -shm once idle (seen with 1.4.12), and a read-only connection cannot
        // open a WAL database without -shm ("unable to open database file"). With no -wal the main file holds
        // everything, so read it as immutable then.
        let wal = FileManager.default.fileExists(atPath: path + "-wal")
        let uri = URL(fileURLWithPath: path).absoluteString + (wal ? "?mode=ro" : "?immutable=1")
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { sqlite3_close(db); return }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)  // the CLI writes these files while it runs
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }
}

/// Just enough protobuf to pull length-delimited fields out by number, following a path of nested messages.
enum Proto {
    static func messages(_ b: ArraySlice<UInt8>, _ path: [Int]) -> [ArraySlice<UInt8>] {
        path.reduce([b]) { level, n in level.flatMap { fields($0, n) } }
    }

    static func strings(_ b: ArraySlice<UInt8>, _ path: [Int]) -> [String] {
        messages(b, path).compactMap { String(bytes: $0, encoding: .utf8) }
    }

    /// The length-delimited fields numbered `number` at the top level of `b`; stops at the first malformed byte.
    private static func fields(_ b: ArraySlice<UInt8>, _ number: Int) -> [ArraySlice<UInt8>] {
        var out: [ArraySlice<UInt8>] = []
        var i = b.startIndex
        while i < b.endIndex {
            guard let key = varint(b, &i) else { break }
            switch key & 7 {
            case 0: guard varint(b, &i) != nil else { return out }
            case 1: i += 8
            case 5: i += 4
            case 2:
                guard let n = varint(b, &i), n <= UInt64(b.endIndex - i) else { return out }
                if key >> 3 == number { out.append(b[i..<(i + Int(n))]) }
                i += Int(n)
            default: return out
            }
        }
        return out
    }

    private static func varint(_ b: ArraySlice<UInt8>, _ i: inout Int) -> UInt64? {
        var r: UInt64 = 0, shift: UInt64 = 0
        while i < b.endIndex, shift < 64 {
            let c = b[i]
            i += 1
            r |= UInt64(c & 0x7f) << shift
            if c < 0x80 { return r }
            shift += 7
        }
        return nil
    }
}

/// The account's Antigravity limits as `agy usage` prints them. The command asks the server and takes seconds,
/// so it runs in the background at most every two minutes and readers get the last answer.
enum AntigravityLimits {
    struct Row: Equatable { let group: String; let limit: UsageInfo.Limit }

    private static var rows: [Row] = []
    private static var fetchedAt = Date.distantPast
    private static var fetching = false
    private static let lock = NSLock()

    /// The limits of the pool the session's model draws from: Gemini models have their own; Claude and GPT
    /// models share the other one.
    static func current(gemini: Bool) -> [UsageInfo.Limit] {
        lock.lock(); defer { lock.unlock() }
        if !fetching, Date().timeIntervalSince(fetchedAt) > 120, let agy = executable {
            fetching = true
            DispatchQueue.global(qos: .utility).async {
                let out = TerminalSource.run(agy, ["usage"])
                lock.lock(); defer { lock.unlock() }
                if let out { rows = parse(out) }
                fetchedAt = Date()
                fetching = false
            }
        }
        return rows.filter { $0.group.hasPrefix("Gemini") == gemini }.map(\.limit)
    }

    /// One line per limit: "Gemini Models\tFive Hour Limit Remaining\t81%\t2026-12-15T09:11:58Z" (agy 1.5.31).
    /// The reset time is empty for an unused pool. Shorter window first, as for Codex.
    static func parse(_ text: String) -> [Row] {
        let iso = ISO8601DateFormatter()
        let rows = text.split(separator: "\n").compactMap { line -> (rank: Int, row: Row)? in
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard cols.count >= 3, let remaining = Double(cols[2].replacingOccurrences(of: "%", with: "")) else { return nil }
            let fiveHour = cols[1].hasPrefix("Five Hour"), weekly = cols[1].hasPrefix("Weekly")
            let label = fiveHour ? String(localized: "5시간") : weekly ? String(localized: "주간") : cols[1]
            let limit = UsageInfo.Limit(label: label, percent: 100 - remaining,
                                        resetsAt: cols.count > 3 ? iso.date(from: cols[3]) : nil)
            return (fiveHour ? 0 : weekly ? 1 : 2, Row(group: cols[0], limit: limit))
        }
        return rows.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.row)
    }

    /// Where agy's installer puts the CLI (Homebrew as a fallback); an app started from Finder has no shell PATH.
    private static let executable: String? = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()
}
