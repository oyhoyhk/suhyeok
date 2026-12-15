import Foundation
import SQLite3
import XCTest
@testable import AgentDeck

/// A conversation database shaped like agy 1.4.12's (steps and gen_metadata hold protobuf), built from scratch so
/// no real conversation (paths, system prompt) lands in the repo.
final class AntigravityTests: XCTestCase {
    private var path: String!

    override func setUp() {
        path = (NSTemporaryDirectory() as NSString).appendingPathComponent("agy-\(UUID().uuidString.prefix(8)).db")
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: path) }

    /// Length-delimited field: key (number, wire type 2), length, bytes.
    private func field(_ number: Int, _ body: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(body.count) + body }
    private func field(_ number: Int, _ text: String) -> [UInt8] { field(number, Array(text.utf8)) }
    private func varint(_ n: Int) -> [UInt8] {
        var n = n, out: [UInt8] = []
        repeat { out.append(UInt8(n & 0x7f) | (n > 0x7f ? 0x80 : 0)); n >>= 7 } while n > 0
        return out
    }

    private func makeDB(steps: [(Int, [UInt8])], model: String? = nil) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob)", nil, nil, nil)
        sqlite3_exec(db, "CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob)", nil, nil, nil)
        func insert(_ sql: String, _ a: Int, _ b: Int?, _ blob: [UInt8]) {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            sqlite3_bind_int(stmt, 1, Int32(a))
            if let b { sqlite3_bind_int(stmt, 2, Int32(b)) }
            blob.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, b == nil ? 2 : 3, $0.baseAddress, Int32(blob.count), nil) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
        for (i, s) in steps.enumerated() { insert("INSERT INTO steps VALUES (?, ?, ?)", i, s.0, s.1) }
        // An integer field before the strings, as in the real records, must be skipped over.
        if let model { insert("INSERT INTO gen_metadata VALUES (?, ?)", 0, nil, field(1, [0x08, 0x96, 0x01] + field(21, model))) }
    }

    private var conversation: [(Int, [UInt8])] {
        [(14, [0x08, 14] + field(19, field(2, "이 폴더 파일 목록"))),
         (15, field(20, field(3, "thinking…") + field(7, field(2, "run_command") + field(3, #"{"CommandLine":"ls","toolSummary":"List files"}"#)))),
         (132, field(140, field(2, field(1, "a.txt\nb.txt")))),
         (15, field(20, field(1, "파일 두 개: a.txt, b.txt")))]
    }

    func testStepsBecomeChatEntries() {
        makeDB(steps: conversation)
        let items = TranscriptRenderer.items(path: path, agent: .antigravity)
        XCTAssertEqual(items.map(\.role), [.me, .tool, .result, .agent])
        XCTAssertEqual(items[0].text, "이 폴더 파일 목록")
        XCTAssertEqual(items[1].text, "run_command · List files")
        XCTAssertEqual(items[2].text, "  ⎿ a.txt\n  ⎿ b.txt")
        XCTAssertEqual(items[3].text, "파일 두 개: a.txt, b.txt")
    }

    func testMalformedPayloadYieldsNothing() {
        makeDB(steps: [(14, [0x9a, 0x01, 0xff, 0xff])])  // field 19 claiming more bytes than there are
        XCTAssertTrue(AntigravitySource.entries(path: path).isEmpty)
    }

    func testRestoreKeepsTheModel() {
        makeDB(steps: conversation, model: "Gemini 3.8 Flash (Low)")
        let e = SessionRestore.Entry(agent: "Antigravity", cwd: "/x", conversation: "c1", title: "t", log: path)
        XCTAssertEqual(SessionRestore.resumeFlags(e), ["--model", "Gemini 3.8 Flash (Low)"])
    }

    func testUntitledConversationIsNamedByItsFirstRequest() {
        makeDB(steps: conversation)
        XCTAssertEqual(AntigravitySource.firstUser(path: path), "이 폴더 파일 목록")
        try? FileManager.default.removeItem(atPath: path)
        XCTAssertNil(AntigravitySource.firstUser(path: path))  // not started yet: no database
    }

    func testModelNameSplitsOffTheEffort() {
        XCTAssertTrue(AntigravitySource.splitModel("Gemini 4 Neon (High)") == ("Gemini 4 Neon", "high"))
        XCTAssertTrue(AntigravitySource.splitModel("Claude Opus 5.5 (XHigh)") == ("Claude Opus 5.5", "xhigh"))
        XCTAssertTrue(AntigravitySource.splitModel("Gemini 3.5 Flash") == ("Gemini 3.5 Flash", nil))
    }

    /// `agy usage` as 1.5.31 prints it: remaining percentages, weekly first, an empty reset for an unused pool.
    func testUsageLimitsParse() {
        let rows = AntigravityLimits.parse("""
            Gemini Models\tWeekly Limit Remaining\t45%\t2026-12-21T10:42:15Z
            Gemini Models\tFive Hour Limit Remaining\t81%\t2026-12-15T09:11:58Z
            Claude and GPT models\tWeekly Limit Remaining\t100%\t
            Claude and GPT models\tFive Hour Limit Remaining\t100%\t

            """)
        let gemini = rows.filter { $0.group == "Gemini Models" }.map(\.limit)
        XCTAssertEqual(gemini.map(\.label), ["5시간", "주간"])
        XCTAssertEqual(gemini[0].resetsAt, ISO8601DateFormatter().date(from: "2026-12-15T09:11:58Z"))
        XCTAssertEqual(rows.count, 4)
        let other = rows.first { $0.group.hasPrefix("Claude") }!.limit
        XCTAssertEqual(other.percent, 0)
        XCTAssertNil(other.resetsAt)
    }

    /// agy 1.5's transcript.jsonl: tool results follow their calls in order, a response without tool calls ends the turn.
    private func writeLog(_ lines: [String]) -> String {
        let log = (NSTemporaryDirectory() as NSString).appendingPathComponent("agy-\(UUID().uuidString.prefix(8)).jsonl")
        FileManager.default.createFile(atPath: log, contents: Data((lines.joined(separator: "\n") + "\n").utf8))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: log) }
        return log
    }

    private var log: [String] {
        [#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-15T04:00:00Z","content":"<USER_REQUEST>\n커밋해줘\n</USER_REQUEST>"}"#,
         #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T04:00:10Z","input_tokens":900,"cache_read_tokens":100,"output_tokens":40,"tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git status\"","toolSummary":"\"Status\""}},{"name":"run_command","args":{"CommandLine":"\"git commit -m \\\"fix\\\"\"","toolSummary":"\"Commit\""}}]}"#,
         #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-15T04:00:20Z","content":"Command exited with code 0.\n\nCommand output:\nclean"}"#,
         #"{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-15T04:00:30Z","content":"Command exited with code 0.\n\nCommand output:\n[main abc123] fix"}"#,
         #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T04:01:00Z","input_tokens":200,"cache_read_tokens":1000,"output_tokens":60,"tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git commit --amend\""}}]}"#,
         #"{"step_index":5,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-15T04:01:05Z","content":"Command exited with code 1.\n\nCommand output:\nerror"}"#,
         #"{"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T04:01:30Z","input_tokens":300,"cache_read_tokens":1200,"output_tokens":25,"content":"커밋했어요"}"#]
    }

    func testTranscriptLogFeedsTheHunt() {
        let p = HuntClock.progress(path: writeLog(log))
        XCTAssertEqual(p.turns, 1)
        XCTAssertEqual(p.commits, 1)  // the failed amend does not count
        XCTAssertEqual(p.mana, 125)
        XCTAssertEqual(p.activeSeconds, 90)
        XCTAssertEqual(p.last, ISO8601DateFormatter().date(from: "2026-12-15T04:01:30Z"))
    }

    func testContextIsTheNewestModelCall() {
        XCTAssertEqual(UsageInfo.antigravityContext(logPath: writeLog(log)), 1500)
        XCTAssertNil(UsageInfo.antigravityContext(logPath: "/nonexistent/transcript.jsonl"))
    }

    func testAgyToolsAnimate() {
        XCTAssertEqual(AgentAction.tool("run_command", input: ["CommandLine": "ls"]).kind, .shell)
        XCTAssertEqual(AgentAction.tool("read_file", input: ["Path": "/a/b.txt"]).detail, "read_file · b.txt")
        XCTAssertEqual(AgentAction.tool("edit_file", input: [:]).kind, .editing)
    }
}
