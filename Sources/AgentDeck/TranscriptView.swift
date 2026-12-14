import Foundation

/// One entry of a conversation log, in display order.
struct ChatItem: Identifiable, Equatable {
    enum Role { case me, agent, tool, result }
    let id: Int
    let role: Role
    let text: String
}

/// Reads the tail of a Claude, Codex or Antigravity conversation log; feeds both the chat view and the terminal-style view.
enum TranscriptRenderer {
    /// Parsed entries per log, extended incrementally as the file grows (logs only ever get appended to).
    /// `dropped` counts entries trimmed off the front, so an entry keeps its id after older ones are trimmed.
    private struct Cached { var offset: UInt64; var entries: [(ChatItem.Role, String)]; var dropped = 0 }
    private static var cache: [String: Cached] = [:]
    private static let lock = NSLock()
    /// How far back the first read goes. Screenshots make single lines over 1 MB, so a small tail
    /// can hold no conversation at all: the first read tries `firstWindow`, then widens to `window`
    /// when that holds fewer than `enough` entries. Huge lines are skipped unparsed.
    private static let firstWindow: UInt64 = 4 * 1024 * 1024
    private static let window: UInt64 = 32 * 1024 * 1024
    private static let enough = 120
    private static let hugeLine = 256 * 1024
    private static let keep = 600

    static func items(path: String, agent: Agent) -> [ChatItem] {
        // Antigravity's log is a SQLite file, not JSON lines.
        if agent == .antigravity { return wrap(Array(AntigravitySource.entries(path: path).suffix(keep))) }
        lock.lock(); defer { lock.unlock() }
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var c: Cached
        if let old = cache[path], old.offset <= size {
            c = extend(old, handle, size: size, agent: agent, midLine: false)
        } else {  // first read, or the file was replaced
            c = extend(Cached(offset: size > firstWindow ? size - firstWindow : 0, entries: []), handle, size: size, agent: agent, midLine: true)
            if c.entries.count < enough, size > firstWindow {
                c = extend(Cached(offset: size > window ? size - window : 0, entries: []), handle, size: size, agent: agent, midLine: true)
            }
        }
        cache[path] = c
        return wrap(c.entries, from: c.dropped)
    }

    /// Parses the complete lines from `c.offset` to `size`; a half-written last line is read again next time.
    private static func extend(_ c: Cached, _ handle: FileHandle, size: UInt64, agent: Agent, midLine: Bool) -> Cached {
        guard size > c.offset else { return c }
        var c = c
        try? handle.seek(toOffset: c.offset)
        let data = handle.readData(ofLength: Int(size - c.offset))
        guard let lastNL = data.lastIndex(of: UInt8(ascii: "\n")) else { return c }
        var chunks = data[data.startIndex...lastNL].split(separator: UInt8(ascii: "\n"))
        if midLine, c.offset > 0, !chunks.isEmpty { chunks.removeFirst() }  // started mid-line
        var parsed: [[String: Any]] = []
        for chunk in chunks {
            if chunk.count > hugeLine {
                parsed.append(["type": "huge"])  // an image-heavy tool result; shown as a placeholder
            } else if let obj = (try? JSONSerialization.jsonObject(with: Data(chunk))) as? [String: Any] {
                parsed.append(obj)
            }
        }
        c.entries += agent == .claude ? claude(parsed) : codex(parsed)
        if c.entries.count > keep {
            c.dropped += c.entries.count - keep
            c.entries.removeFirst(c.entries.count - keep)
        }
        c.offset += UInt64(data.distance(from: data.startIndex, to: lastNL) + 1)
        return c
    }

    private static func wrap(_ e: [(ChatItem.Role, String)], from first: Int = 0) -> [ChatItem] {
        e.enumerated().map { ChatItem(id: first + $0.offset, role: $0.element.0, text: $0.element.1) }
    }

    static func render(path: String, agent: Agent, maxBlocks: Int = 120) -> String {
        items(path: path, agent: agent).suffix(maxBlocks).map { item in
            switch item.role {
            case .me: return "❯ " + item.text
            case .agent, .tool: return "⏺ " + item.text
            case .result: return item.text
            }
        }.joined(separator: "\n\n")
    }

    private static func claude(_ lines: [[String: Any]]) -> [(ChatItem.Role, String)] {
        var out: [(ChatItem.Role, String)] = []
        for line in lines {
            if line["type"] as? String == "huge" { out.append((.result, "  ⎿ " + String(localized: "(이미지 등 큰 결과)"))); continue }
            // A message typed while the agent is busy is logged at once as a queue "enqueue", and again as a
            // queued_command attachment when the agent picks it up; show the first, skip the repeat below.
            if line["type"] as? String == "queue-operation", line["operation"] as? String == "enqueue",
               let p = (line["content"] as? String).map(unwrapPaste), !p.hasPrefix("<") {
                out.append((.me, p))
                continue
            }
            // Messages typed while the agent was busy are stored as queued_command attachments.
            if let a = line["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
               (a["origin"] as? [String: Any])?["kind"] as? String == "human", let p = (a["prompt"] as? String).map(unwrapPaste) {
                if !out.contains(where: { $0.0 == .me && $0.1 == p }) { out.append((.me, p)) }
                continue
            }
            guard line["isMeta"] as? Bool != true, let msg = line["message"] as? [String: Any] else { continue }
            let type = line["type"] as? String
            if let raw = msg["content"] as? String {
                let s = unwrapPaste(raw)
                if type == "user", !s.hasPrefix("<") { out.append((.me, s)) }
                else if type == "user", let c = slashCommand(s) { out.append((.me, c)) }
                else if type == "user", let c = tag("bash-input", in: s) { out.append((.me, "! " + c)) }
                else if type == "user", let o = tag("bash-stdout", in: s) {
                    let all = [o, tag("bash-stderr", in: s) ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
                    out.append((.result, all.isEmpty ? String(localized: "(출력 없음)") : all))
                }
                continue
            }
            for item in msg["content"] as? [[String: Any]] ?? [] {
                switch (type, item["type"] as? String) {
                case ("user", "text"?):
                    if let t = (item["text"] as? String).map(unwrapPaste), !t.hasPrefix("<") { out.append((.me, t)) }
                case ("assistant", "text"?):
                    if let t = item["text"] as? String { out.append((.agent, t)) }
                case ("assistant", "tool_use"?):
                    let a = AgentAction.tool(item["name"] as? String ?? "", input: item["input"] as? [String: Any] ?? [:])
                    out.append((.tool, a.detail))
                case ("user", "tool_result"?):
                    out.append((.result, result(item["content"])))
                default: break
                }
            }
        }
        return out
    }

    /// Pasted text is logged as <pasted_content id="…">…</pasted_content id="…">; drop the tags so it reads as typed.
    private static func unwrapPaste(_ s: String) -> String {
        guard s.contains("<pasted_content") else { return s }
        return s.replacingOccurrences(of: #"<pasted_content[^>]*>\n?|\n?</pasted_content[^>]*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A slash command the user typed ("/clear", "/model haiku"), logged as <command-name>…<command-args>… tags.
    private static func slashCommand(_ s: String) -> String? {
        guard let name = tag("command-name", in: s), name.hasPrefix("/") else { return nil }
        let args = tag("command-args", in: s) ?? ""
        return args.isEmpty ? name : name + " " + args
    }

    /// Text between <t> and </t>; also reads "!" shell-mode records (<bash-input>, <bash-stdout>, <bash-stderr>).
    private static func tag(_ t: String, in s: String) -> String? {
        guard let a = s.range(of: "<\(t)>"), let b = s.range(of: "</\(t)>", range: a.upperBound..<s.endIndex) else { return nil }
        return s[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func codex(_ lines: [[String: Any]]) -> [(ChatItem.Role, String)] {
        var out: [(ChatItem.Role, String)] = []
        for line in lines where line["type"] as? String == "response_item" {
            guard let p = line["payload"] as? [String: Any] else { continue }
            switch p["type"] as? String {
            case "message":
                let texts = (p["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                    .filter { !$0.hasPrefix("<") && !$0.hasPrefix("# AGENTS.md") }
                guard let t = texts.first else { continue }
                if p["role"] as? String == "user" { out.append((.me, t)) }
                if p["role"] as? String == "assistant" { out.append((.agent, t)) }
            case "function_call", "custom_tool_call":
                let args = p["arguments"] as? String ?? p["input"] as? String ?? ""
                let input = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any]
                out.append((.tool, AgentAction.tool(p["name"] as? String ?? "", input: input ?? ["cmd": args]).detail))
            case "function_call_output", "custom_tool_call_output":
                out.append((.result, result(p["output"])))
            default: break
            }
        }
        return out
    }

    /// Tool output, clipped to a few lines like the CLI does.
    private static func result(_ content: Any?) -> String {
        var text = ""
        if let s = content as? String { text = s }
        else if let items = content as? [[String: Any]] {
            text = items.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if text.isEmpty, !items.isEmpty { text = String(localized: "(이미지 등 \(items.count)개 항목)") }
        } else if let d = content as? [String: Any], let s = d["output"] as? String { text = s }
        return clip(text)
    }

    /// Tool output text, first six lines.
    static func clip(_ text: String) -> String {
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = rows.prefix(6).map { "  ⎿ " + $0 }.joined(separator: "\n")
        return rows.count > 6 ? shown + "\n  ⎿ … " + String(localized: "+\(rows.count - 6)줄") : shown
    }
}
