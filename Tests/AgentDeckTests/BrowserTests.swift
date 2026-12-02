import Foundation
import XCTest
@testable import AgentDeck

final class BrowserTests: XCTestCase {
    private let config = Browser.Config(profile: "Default", rules: ["suno.com": "Profile 1", "studio.suno.com": "Profile 6"])

    private func profile(_ s: String) -> String? { Browser.profile(for: URL(string: s)!, config: config) }

    func testUnlistedHostsUseTheDefaultProfile() {
        XCTAssertEqual(profile("https://claude.ai/code/artifact/x"), "Default")
        XCTAssertEqual(profile("http://localhost:4319/"), "Default")
    }

    func testRuleMatchesTheHostAndItsSubdomains() {
        XCTAssertEqual(profile("https://suno.com/create"), "Profile 1")
        XCTAssertEqual(profile("https://auth.suno.com/x"), "Profile 1")
        XCTAssertEqual(profile("https://notsuno.com/"), "Default")
    }

    func testMostSpecificRuleWins() {
        XCTAssertEqual(profile("https://studio.suno.com/"), "Profile 6")
    }

    func testNonWebLinksStayWithTheSystem() {
        XCTAssertNil(profile("file:///tmp/a.txt"))
        XCTAssertNil(profile("mailto:a@b.c"))
    }

    func testAutomationChromesAreTheOnesWithTheirOwnDataDir() {
        XCTAssertTrue(Browser.isAutomation(["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                                            "--remote-debugging-port=9231", "--user-data-dir=/Users/x/fiverr_chrome"]))
        XCTAssertFalse(Browser.isAutomation(["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"]))
    }

    func testArgumentsOfOwnProcess() {
        let args = Browser.arguments(of: getpid())
        XCTAssertEqual(args, CommandLine.arguments)
    }

    func testConfigWithoutRulesDecodes() throws {
        let c = try JSONDecoder().decode(Browser.Config.self, from: Data(#"{"profile":"Default"}"#.utf8))
        XCTAssertEqual(Browser.profile(for: URL(string: "https://suno.com")!, config: c), "Default")
    }
}
