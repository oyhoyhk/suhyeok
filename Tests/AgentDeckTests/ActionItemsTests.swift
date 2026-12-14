import XCTest
@testable import AgentDeck

final class ActionItemsTests: XCTestCase {
    func testParseReadsOnlyChecklistLines() {
        let items = ActionItems.parse("# notes\n- [ ] 커밋 여부 결정\n  - [x] 측정 다시 하기\n- plain bullet\n- [ ]   \n- [X] 끝난 일")
        XCTAssertEqual(items, [.init(text: "커밋 여부 결정", done: false), .init(text: "측정 다시 하기", done: true),
                               .init(text: "끝난 일", done: true)])
    }

    func testDiffReportsAddDoneReopenRemove() {
        let t = Date(timeIntervalSince1970: 0)
        let old: [ActionItems.Item] = [.init(text: "a", done: false), .init(text: "b", done: true), .init(text: "c", done: false)]
        let new: [ActionItems.Item] = [.init(text: "a", done: true), .init(text: "b", done: false), .init(text: "d", done: false)]
        XCTAssertEqual(ActionItems.diff(old: old, new: new, at: t).map { "\($0.kind.rawValue):\($0.text)" },
                       ["done:a", "reopened:b", "added:d", "removed:c"])
        XCTAssertEqual(ActionItems.diff(old: new, new: new, at: t), [])
    }

    func testToggleWritesFileAndLogsOnce() throws {
        let id = "test-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: ActionItems.dir, withIntermediateDirectories: true)
        defer { for ext in ["md", "log", "seen"] { try? FileManager.default.removeItem(atPath: ActionItems.dir + "/\(id).\(ext)") } }
        try "- [ ] 커밋 여부 결정\n- [ ] 메모리 저장".write(toFile: ActionItems.path(id), atomically: true, encoding: .utf8)
        ActionItems.record(id)
        ActionItems.toggle(id, text: "메모리 저장")
        ActionItems.record(id)  // nothing new: must not log the toggle twice
        XCTAssertEqual(ActionItems.read(id), [.init(text: "커밋 여부 결정", done: false), .init(text: "메모리 저장", done: true)])
        XCTAssertEqual(ActionItems.history(id).map { "\($0.kind.rawValue):\($0.text)" },
                       ["added:커밋 여부 결정", "added:메모리 저장", "done:메모리 저장"])
    }
}
