import AppKit

/// Web links can go to a chosen Chrome profile instead of whichever Chrome macOS picks: with several Chrome
/// instances running (automation ones with their own --user-data-dir), the system hands a URL to the most
/// recently launched one. Off unless ~/Library/Application Support/Suhyeok/browser.json exists, e.g.
/// {"profile": "Default", "rules": {"suno.com": "Profile 1"}} (rules match the host and its subdomains).
enum Browser {
    struct Config: Decodable {
        var profile: String
        var rules: [String: String]?
    }

    static let configPath = FileManager.default.homeDirectoryForCurrentUser.path
        + "/Library/Application Support/Suhyeok/browser.json"
    private static let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    /// The profile directory for `url`, or nil for links that are not web pages.
    static func profile(for url: URL, config: Config) -> String? {
        guard url.scheme == "http" || url.scheme == "https", let host = url.host?.lowercased() else { return nil }
        let rule = (config.rules ?? [:])
            .filter { host == $0.key || host.hasSuffix("." + $0.key) }
            .max { $0.key.count < $1.key.count }
        return rule?.value ?? config.profile
    }

    /// True when Chrome took the link; false leaves it to the system.
    static func open(_ url: URL) -> Bool {
        guard let data = FileManager.default.contents(atPath: configPath),
              let config = try? JSONDecoder().decode(Config.self, from: data),
              let profile = profile(for: url, config: config),
              FileManager.default.isExecutableFile(atPath: chrome) else { return false }
        // Running the binary with the default user-data-dir hands the URL to the main Chrome, or starts it.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: chrome)
        p.arguments = ["--profile-directory=\(profile)", url.absoluteString]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        bringMainChromeForward()
        return true
    }

    /// The hand-off opens the tab but leaves Chrome behind 수혁: a process started outside LaunchServices does not
    /// activate the app, so activate the main Chrome ourselves. If Chrome was not running, the hand-off is starting it.
    private static func bringMainChromeForward(retries: Int = 8) {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome")
            .first(where: { !isAutomation(arguments(of: $0.processIdentifier)) }) {
            app.activate()
            return
        }
        guard retries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { bringMainChromeForward(retries: retries - 1) }
    }

    /// Automation Chromes (CDP scouts) run with their own --user-data-dir; the main one uses the default.
    static func isAutomation(_ args: [String]) -> Bool { args.contains { $0.hasPrefix("--user-data-dir") } }

    /// A process's argv, read with sysctl KERN_PROCARGS2 (argc, exec path, padding, then the arguments).
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = MemoryLayout<Int32>.size
        while i < size, buf[i] != 0 { i += 1 }  // exec path
        while i < size, buf[i] == 0 { i += 1 }  // padding
        var out: [String] = []
        while out.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            out.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return out
    }
}
