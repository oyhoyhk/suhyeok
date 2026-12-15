import AppKit
import SQLite3
import SwiftUI

/// What the main window shows.
enum Pane: Hashable {
    case world, list
    case guild             // crystals, hiring, ledger trust
    case market            // character market
    case hosted(String)    // tmux session on 수혁's server: full interactive terminal
    case external(String)  // AgentSession.id running in another terminal: read-only view
}

/// A past conversation that can be resumed inside 수혁.
struct RecentConversation: Identifiable, Hashable {
    let id: String  // Claude session id, Codex thread id or Antigravity conversation id
    let agent: Agent
    let cwd: String
    let title: String
    let updated: Date
}

enum RecentSource {
    static func load(excluding live: Set<String>, days: Double = 7, limit: Int = 30) -> [RecentConversation] {
        let since = Date().addingTimeInterval(-days * 86400)
        return (claude(since: since) + codex(since: since) + antigravity(since: since))
            .filter { !live.contains($0.id) }
            .sorted { $0.updated > $1.updated }
            .prefix(limit).map { $0 }
    }

    /// Title and cwd per log, kept while the file's modification time is unchanged.
    private static var parsed: [String: (modified: Date, title: String?, cwd: String?)] = [:]
    private static let lock = NSLock()

    private static func claude(since: Date) -> [RecentConversation] {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: ClaudeSource.projectsDir)
        var files: [(String, Date)] = []
        // Listing with the modification date prefetched reads it in bulk (getattrlistbulk); a stat per file
        // over thousands of logs cost about 0.3 s every 30 s.
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let logs = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in logs where url.pathExtension == "jsonl" {
                if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m > since {
                    files.append((url.path, m))
                }
            }
        }
        lock.lock(); defer { lock.unlock() }
        return files.sorted { $0.1 > $1.1 }.prefix(60).compactMap { path, modified in
            var title: String?, cwd: String?
            if let p = parsed[path], p.modified == modified {
                (title, cwd) = (p.title, p.cwd)
            } else {
                for line in JSONLTail.lines(path: path, maxBytes: 256 * 1024).reversed() {
                    if title == nil, line["type"] as? String == "ai-title" { title = line["aiTitle"] as? String }
                    if cwd == nil { cwd = line["cwd"] as? String }
                    if title != nil, cwd != nil { break }
                }
                parsed[path] = (modified, title, cwd)
            }
            // Headless runs (claude -p) have no title and are not worth resuming by hand.
            guard let title, let cwd else { return nil }
            let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return RecentConversation(id: id, agent: .claude, cwd: cwd, title: title, updated: modified)
        }
    }

    private static func codex(since: Date) -> [RecentConversation] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(CodexSource.dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        let sql = """
            SELECT id, cwd, title, updated_at_ms FROM threads
            WHERE archived = 0 AND source != 'exec' AND updated_at_ms > ? ORDER BY updated_at_ms DESC LIMIT 30
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(since.timeIntervalSince1970 * 1000))
        var out: [RecentConversation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            let title = col(2)
            out.append(RecentConversation(id: col(0), agent: .codex, cwd: col(1),
                                          title: title.isEmpty ? String(localized: "Codex 대화") : oneLine(title, limit: 60),
                                          updated: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 3)) / 1000)))
        }
        return out
    }

    /// Subagent conversations are left out; so are rows without a folder (the desktop app's, imported into the table).
    private static func antigravity(since: Date) -> [RecentConversation] {
        AntigravitySource.summaries().compactMap { s in
            guard let updated = s.updated, updated > since, !s.cwd.isEmpty, s.parent.isEmpty else { return nil }
            return RecentConversation(id: s.id, agent: .antigravity, cwd: s.cwd,
                                      title: oneLine(s.title.isEmpty ? AntigravitySource.firstUser(path: AntigravitySource.conversationPath(s.id))
                                                         ?? String(localized: "Antigravity 대화") : s.title, limit: 60),
                                      updated: updated)
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject private var updater = Updater.shared
    @State private var showMigrate = false
    @State private var showWorktrees = false
    @State private var confirmUpdate = false
    @State private var migrating: AgentSession?
    @AppStorage("recentExpanded") private var recentExpanded = false

    var body: some View {
        NavigationSplitView {
            List(selection: $store.selection) {
                Section {
                    Label("월드", systemImage: "map").tag(Pane.world)
                    Label("목록", systemImage: "list.bullet.rectangle").tag(Pane.list)
                    Label("길드 · 결정", systemImage: "diamond").tag(Pane.guild)
                    Label("캐릭터 마켓", systemImage: "bag").tag(Pane.market)
                }
                Section {
                    let agents = store.hosted.filter { $0.agent != nil }
                    if !store.closedSessions.isEmpty {
                        ClosedSessionsOffer(entries: store.closedSessions, reopening: store.reopening,
                                            onReopen: { Task { await store.reopenClosedSessions() } },
                                            onDismiss: store.dismissClosedSessions)
                    }
                    if agents.isEmpty {
                        Text("＋ 버튼으로 새 세션 시작").font(.caption).foregroundStyle(.secondary)
                    }
                    sortedRows(agents.map(hostedItem))
                } header: {
                    HStack {
                        Text("수혁 세션")
                        Spacer()
                        Button("워크트리…") { showWorktrees = true }.buttonStyle(.borderless).font(.caption)
                    }
                }
                let shells = store.hosted.filter { $0.agent == nil && $0.name != TmuxEngine.panelName }
                if !shells.isEmpty {
                    Section("터미널") { sortedRows(shells.map(hostedItem)) }
                }
                Section {
                    sortedRows(store.sessions.filter { $0.hostedName == nil && $0.parentId == nil }.map { s in
                        SidebarItem(id: s.id, tag: .external(s.id), title: s.name, subtitle: s.agent.rawValue + " · " + s.project,
                                    session: s, cwd: s.cwd, created: s.startedAt, hosted: nil, agent: s.agent, detail: s.project)
                    })
                } header: {
                    HStack {
                        Text("다른 터미널")
                        Spacer()
                        Button("수혁으로 옮기기…") { showMigrate = true }.buttonStyle(.borderless).font(.caption)
                    }
                }
                Section("최근 대화", isExpanded: $recentExpanded) {
                    ForEach(store.recent.prefix(15)) { r in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.title).lineLimit(1)
                                HStack(spacing: 4) {
                                    AgentBadge(agent: r.agent)
                                    Text("\((r.cwd as NSString).lastPathComponent) · \(duration(since: r.updated)) 전")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            Button("이어서") { store.resume(r) }.controlSize(.small)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .top, spacing: 0) {
                SidebarSortBar().background(.bar)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .toolbar {
                ToolbarItem {
                    Button { store.showingNewSession = true } label: { Label("새 세션", systemImage: "plus") }
                        .keyboardShortcut("n")
                }
            }
            .safeAreaInset(edge: .bottom) { updateBanner }
        } detail: {
            GeometryReader { geo in
                VStack(spacing: 0) {
                    detailPane.frame(maxHeight: .infinity)
                    if store.terminalPanelOpen { BottomTerminal(store: store, maxHeight: geo.size.height - 200) }
                }
            }
        }
        .toolbar { ToolbarItem(placement: .principal) { TalkModeToggle(store: store) } }
        .sheet(isPresented: $store.showingNewSession) { NewSessionSheet(store: store) }
        .sheet(isPresented: $showMigrate) { MigrationSheet(store: store) }
        .sheet(isPresented: $showWorktrees) { WorktreesSheet(store: store) }
        .endSessionDialog(store: store, ending: $store.ending, migrating: $migrating)
        .onAppear { updater.start(); TerminalPanelKey.install(store) }
        // `exit` in the panel ends its shell; hide the panel instead of showing a dead terminal.
        .onChange(of: store.hosted.contains { $0.name == TmuxEngine.panelName }) { _, running in
            if !running { store.terminalPanelOpen = false }
        }
        .confirmationDialog("수혁을 업데이트할까요?", isPresented: $confirmUpdate) {
            Button("업데이트 후 다시 열기") { updater.upgrade() }
        } message: {
            Text(updater.viaBrew
                 ? "brew로 새 버전을 설치하고 앱을 다시 엶. 실행 중인 에이전트 세션은 tmux에 있어 끊기지 않음."
                 : "brew로 설치한 앱이 아니라서 GitHub 릴리스 페이지를 엶.")
        }
    }

    @ViewBuilder private var detailPane: some View {
        switch store.selection {
        case .world: WorldView(store: store)
        case .list: BoardView(store: store)
        case .guild: GuildView()
        case .market: MarketView()
        case .hosted(let name): HostedSessionView(store: store, name: name)
        case .external(let id): ExternalSessionView(store: store, id: id)
        }
    }

    private func hostedItem(_ h: TmuxEngine.Hosted) -> SidebarItem { store.hostedItem(h) }

    @AppStorage(SidebarSort.key) private var sortKey = SidebarSort.lastActivity.rawValue
    @AppStorage(SidebarSort.ascendingKey) private var ascending = false

    /// Agent rows in the order chosen at the top of the sidebar; with "폴더별", under a header per folder.
    @ViewBuilder private func sortedRows(_ items: [SidebarItem]) -> some View {
        let groups = store.ordered(items, by: SidebarSort(rawValue: sortKey) ?? .lastActivity, ascending: ascending)
        ForEach(groups, id: \.folder) { group in
            if let folder = group.folder {
                Label(folder, systemImage: "folder").font(.caption.bold()).foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            ForEach(group.items) { item in
                SessionRow(title: item.title, subtitle: item.detail ?? item.subtitle, agent: item.agent, session: item.session, store: store)
                    .tag(item.tag)
                    .contextMenu {
                        if let s = item.session {
                            AgentMenu(store: store, session: s, ending: $store.ending, migrating: $migrating)
                        } else if let h = item.hosted {
                            Button("세션 종료", role: .destructive) { store.kill(h.name) }
                            if Worktree.isManaged(h.cwd) {
                                Button("종료하고 워크트리 정리", role: .destructive) {
                                    store.kill(h.name)
                                    Task { await removeWorktree(h.cwd) }
                                }
                            }
                        }
                    }
                // Sessions this agent started (e.g. `claude -p` from its scripts), nested under it.
                if let s = item.session {
                    ForEach(store.children(of: s)) { c in
                        ChildSessionRow(session: c, store: store).tag(store.pane(for: c))
                    }
                    ForEach(s.subagents) { w in SubagentRow(work: w) }
                }
            }
        }
    }

    /// Sidebar footer: shows only when a newer release exists or an upgrade is running.
    @ViewBuilder private var updateBanner: some View {
        switch updater.state {
        case .available(let v):
            Button { confirmUpdate = true } label: {
                Label("업데이트 \(v) 설치 (현재 \(updater.current))", systemImage: "arrow.down.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).padding(10)
        case .upgrading:
            HStack { ProgressView().controlSize(.small); Text("업데이트 중… 끝나면 다시 열림").font(.caption) }.padding(10)
        case .failed(let msg):
            Text(msg).font(.caption).foregroundStyle(.red).padding(10)
        case .idle:
            EmptyView()
        }
    }
}

/// "ㄴ 한별 - Bash · …": a session running under another one's process, shown beneath it.
struct ChildSessionRow: View {
    let session: AgentSession
    @ObservedObject var store: SessionStore

    var body: some View {
        HStack(spacing: 6) {
            Text("ㄴ").foregroundStyle(.secondary)
            Circle().fill(session.activity.color).frame(width: 6, height: 6)
            Text(store.agentName(for: session)).font(.caption.bold()).fixedSize()
            // The last action is only news while it runs; a finished child would keep saying "답변 작성 중".
            Text("- " + (session.activity == .working ? session.action?.detail ?? session.name : session.name))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.leading, 12)
    }
}

/// An Agent-tool subagent working inside its parent's process: no session to open, so it only says what it is doing.
struct SubagentRow: View {
    let work: SubagentWork

    var body: some View {
        HStack(spacing: 6) {
            Text("ㄴ").foregroundStyle(.secondary)
            Image(systemName: work.action?.symbol ?? "person.2.fill").font(.caption2).foregroundStyle(Activity.working.color)
            Text(work.title).font(.caption.bold()).lineLimit(1).layoutPriority(1)
            if let a = work.action {
                Text("- " + a.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.leading, 12)
    }
}

/// Agents this one is talking with through `--msg`: peers, unlike the "ㄴ" rows of sessions it started.
struct TalkChip: View {
    let partners: [AgentSession]
    @ObservedObject var store: SessionStore

    var body: some View {
        if !partners.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: partners.count == 1 ? "bubble.left.and.bubble.right.fill" : "person.3.fill")
                Text(partners.count == 1 ? store.agentName(for: partners[0]) : String(localized: "\(partners.count)명"))
            }
            .font(.caption2.bold())
            .foregroundStyle(TalkChip.tint)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(Capsule().stroke(TalkChip.tint.opacity(0.7), lineWidth: 1))
            .fixedSize()
            .help(String(localized: "대화 중: \(partners.map { store.agentName(for: $0) }.joined(separator: ", "))"))
        }
    }

    static let tint = Color(red: 0.35, green: 0.8, blue: 0.85)
}

struct SessionRow: View {
    let title: String
    let subtitle: String
    var agent: Agent? = nil
    let session: AgentSession?
    @ObservedObject var store: SessionStore

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(session?.activity.color ?? .secondary).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if let s = session {
                        // Same pill as the name tag on the map: colored by the agent's working folder.
                        Text(store.agentName(for: s))
                            .font(.callout.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(projectColor(s.cwd).opacity(0.85), in: Capsule())
                            .fixedSize()
                    }
                    Text(title).lineLimit(1)
                }
                HStack(spacing: 4) {
                    if let agent { AgentBadge(agent: agent) }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let s = session { TalkChip(partners: store.partners(of: s), store: store) }
                }
            }
            Spacer(minLength: 4)
            if let s = session, let doing = store.working[s.id] {
                ProgressView().controlSize(.mini)
                Text(doing).font(.caption2).foregroundStyle(.secondary)
            } else if let s = session {
                // Time since the agent last did anything (newest log entry), refreshed every 30 s.
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    let last = store.lastActivity(for: s)
                    Text(s.status == .busy ? String(localized: "작업 중") : last.map(Self.ago) ?? "")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(s.status == .busy ? Color.green : Self.staleColor(last))
                        .help(last.map { String(localized: "마지막 동작 \($0.formatted(date: .abbreviated, time: .shortened))") } ?? "")
                }
            }
        }
    }

    static func ago(_ d: Date) -> String {
        let m = max(0, Int(-d.timeIntervalSinceNow / 60))
        if m < 1 { return String(localized: "방금") }
        if m < 60 { return String(localized: "\(m)분 전") }
        if m < 60 * 24 { return String(localized: "\(m / 60)시간 전") }
        return String(localized: "\(m / 1440)일 전")
    }

    /// Recent activity reads normal; anything idle for over an hour (the hunt reset) fades.
    static func staleColor(_ d: Date?) -> Color {
        guard let d else { return .secondary }
        return -d.timeIntervalSinceNow < 3600 ? .primary : .secondary
    }
}

/// Which CLI runs a session, as a small rounded square in its brand-like color, so Claude, Codex and agy rows
/// tell apart at a glance.
struct AgentBadge: View {
    let agent: Agent

    var body: some View {
        Text(label)
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .fixedSize()
            .help(agent.rawValue)
    }

    private var label: String {
        switch agent {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "agy"
        }
    }

    private var color: Color {
        switch agent {
        case .claude: return Color(red: 0.80, green: 0.44, blue: 0.32)       // clay orange
        case .codex: return Color(red: 0.25, green: 0.27, blue: 0.30)        // graphite
        case .antigravity: return Color(red: 0.26, green: 0.52, blue: 0.96)  // blue
        }
    }
}

/// [대화 | 터미널] switch shared by session pages; starts from the Settings default.
struct ModePicker: View {
    @Binding var mode: OpenMode?
    @AppStorage(OpenMode.storageKey) private var defaultMode = OpenMode.dialogue.rawValue

    var body: some View {
        Picker("", selection: Binding(get: { mode ?? OpenMode(rawValue: defaultMode) ?? .dialogue }, set: { mode = $0 })) {
            ForEach(OpenMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented).fixedSize()
    }

    static func effective(_ mode: OpenMode?) -> OpenMode {
        mode ?? OpenMode(rawValue: UserDefaults.standard.string(forKey: OpenMode.storageKey) ?? "") ?? .dialogue
    }
}

struct HostedSessionView: View {
    @ObservedObject var store: SessionStore
    let name: String
    @State private var confirmKill = false
    @State private var mode: OpenMode?
    @State private var showChanges = false
    /// Whether the session folder is in a git checkout; nil until checked. Outside one there are no changes to show.
    @State private var inRepo: Bool?
    /// A menu the agent shows before it has a session (the folder trust check), answered from the card above the terminal.
    @State private var startupMenu: TerminalMenu?
    @AppStorage("changesWidth") private var changesWidth = 560.0
    @AppStorage("changesHeight") private var changesHeight = 340.0

    var body: some View {
        let h = store.hosted.first { $0.name == name }
        let s = store.session(hosted: name)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(s?.activity.color ?? .secondary).frame(width: 8, height: 8)
                if let s { Text(store.agentName(for: s)).font(.headline) }
                Text(s?.name ?? h?.title ?? name).lineLimit(1)
                if let a = s?.action, s?.activity == .working {
                    Label(a.detail, systemImage: a.symbol).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if s != nil { ModePicker(mode: $mode) }
                if s?.agent == .claude, s?.conversationId != nil { ActionItemsToggle() }
                if h != nil {
                    Toggle(isOn: $showChanges) { Label("변경사항", systemImage: "plusminus") }
                        .toggleStyle(.button).controlSize(.small)
                        .disabled(inRepo == false)
                        .help(inRepo == false ? "이 폴더는 git 저장소가 아니라 볼 변경사항이 없음"
                              : "이 폴더에서 마지막 커밋 이후 바뀐 내용을 옆에 열기 — 줄에 코멘트를 달아 에이전트에게 보내고 커밋")
                }
                Text((h?.cwd ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Button(role: .destructive) { confirmKill = true } label: { Image(systemName: "stop.circle") }
                    .buttonStyle(.borderless).help("세션 종료")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            GeometryReader { geo in
                // Beside the session when both fit, else below it (a split pane is usually too narrow for two columns).
                // AnyLayout keeps the session view in place when this flips, so its terminal is not re-attached.
                let below = geo.size.width < changesWidth + 520
                let layout = below ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                layout {
                    Group {
                        if h == nil {
                            Text("종료된 세션").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if let s, ModePicker.effective(mode) == .dialogue {
                            // .id: a new session gets fresh state (messages, draft, pending bubbles), never the previous one's.
                            DialogueView(store: store, sessionId: s.id).id(s.id).padding(10)
                        } else {
                            // Agents not yet sent a message (no Codex thread or agy summary yet) and still starting: terminal only.
                            VStack(spacing: 0) {
                                if s == nil, let m = startupMenu { StartupMenuCard(menu: m) { i in
                                    startupMenu = nil
                                    Task.detached { _ = HostedMenu.choose(name, index: i) }
                                }.padding(10) }
                                EmbeddedTerminal(name: name).id(name)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showChanges, let cwd = h?.cwd {
                        DragDivider(axis: below ? .vertical : .horizontal, value: below ? $changesHeight : $changesWidth,
                                    range: below ? 200...900 : 340...1400)
                        ChangesView(cwd: cwd, session: s, onClose: { showChanges = false }).id(cwd)
                            .frame(width: below ? nil : changesWidth, height: below ? changesHeight : nil)
                    }
                }
            }
        }
        // Until the agent has a session, look for a menu on its screen (the folder trust check on a first start).
        .task(id: s == nil && h?.agent != nil ? name : nil) {
            guard s == nil, h?.agent != nil else { startupMenu = nil; return }
            while !Task.isCancelled {
                let found = await Task.detached { HostedMenu.read(name) }.value
                if found != startupMenu { startupMenu = found }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task(id: h?.cwd) {
            guard let cwd = h?.cwd else { return }
            let found = await Task.detached { Worktree.repoRoot(of: cwd) != nil }.value
            inRepo = found
            if !found { showChanges = false }
        }
        .confirmationDialog("이 세션을 종료할까요?", isPresented: $confirmKill) {
            Button("종료", role: .destructive) { store.kill(name) }
            if let path = h?.cwd, Worktree.isManaged(path) {
                Button("종료하고 워크트리 정리", role: .destructive) {
                    store.kill(name)
                    Task { await removeWorktree(path) }
                }
            }
        } message: {
            Text(store.hosted.first { $0.name == name }?.agent == nil
                 ? "셸과 그 안에서 실행 중인 명령이 끝남."
                 : "에이전트 프로세스가 끝남. 대화 기록은 남아 '최근 대화'에서 이어서 열 수 있음.")
        }
    }
}

/// The choices of a menu the agent shows before it has a session, e.g. "Yes, I trust this folder" on a first start.
struct StartupMenuCard: View {
    let menu: TerminalMenu
    let onChoose: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(menu.question.map(DialogueView.translate) ?? String(localized: "에이전트가 시작 전에 확인을 기다림"),
                  systemImage: "list.bullet.circle.fill").font(.callout.bold())
                .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
            if let c = menu.context {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(c).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).fixedSize().padding(8)
                }
                .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            }
            ForEach(Array(menu.options.enumerated()), id: \.offset) { i, o in
                Button { onChoose(i) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(i + 1). \(o.label)").fontWeight(i == menu.selected ? .semibold : .regular)
                        if let d = o.detail { Text(d).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.white.opacity(i == menu.selected ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(Color(red: 0.2, green: 0.16, blue: 0.05).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(red: 0.85, green: 0.68, blue: 0.25), lineWidth: 1.5))
    }
}

struct ExternalSessionView: View {
    @ObservedObject var store: SessionStore
    let id: String
    @State private var confirmMove = false
    @State private var mode: OpenMode?

    private func origin(_ s: AgentSession) -> String {
        if let p = s.parentId, let parent = store.sessions.first(where: { $0.id == p }) {
            let who = store.agentName(for: parent)
            return s.pid == nil ? String(localized: "\(who)가 실행했던 하위 세션 — 끝나서 기록만 볼 수 있음")
                : SessionInput.canSend(s) ? String(localized: "\(who)가 실행 중인 하위 세션")
                : String(localized: "\(who)가 실행 중인 하위 세션 — 입력은 받을 수 없어 보기만 가능")
        }
        return SessionInput.canSend(s) ? String(localized: "다른 터미널에서 실행 중인 세션 — 지시는 그 터미널로 전달됨")
            : String(localized: "다른 터미널에서 실행 중인 세션 — 이 터미널은 입력을 받을 수 없어 보기만 가능")
    }

    var body: some View {
        if let s = store.sessions.first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(s.activity.color).frame(width: 8, height: 8)
                    Text(store.agentName(for: s)).font(.headline)
                    Text(s.name).lineLimit(1)
                    Spacer()
                    ModePicker(mode: $mode)
                    if s.conversationId != nil, s.parentId == nil {
                        Button("수혁으로 옮기기") { confirmMove = true }
                    }
                }
                Text(origin(s))
                    .font(.caption).foregroundStyle(.secondary)
                if ModePicker.effective(mode) == .dialogue {
                    DialogueView(store: store, sessionId: s.id).id(s.id)
                } else {
                    TerminalPanel(session: s)
                }
            }
            .padding(12)
            .sheet(isPresented: $confirmMove) { MigrationSheet(store: store, only: s.id) }
        } else {
            Text("종료된 세션").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct NewSessionSheet: View {
    @ObservedObject var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var agent: Agent = .claude
    @State private var cwd = FileManager.default.homeDirectoryForCurrentUser.path
    @State private var prompt = ""
    /// Repo containing `cwd`, looked up when the folder changes; the worktree option shows only inside a repo.
    @State private var repo: String?
    @State private var useWorktree = false
    @State private var branch = Worktree.defaultBranch()
    /// Once the user types a branch name, the prompt no longer renames it.
    @State private var branchEdited = false
    @State private var creating = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("새 세션").font(.title2.bold())
            Picker("에이전트", selection: $agent) {
                Text("Claude Code").tag(Agent.claude)
                Text("Codex").tag(Agent.codex)
                Text("Antigravity").tag(Agent.antigravity)
            }
            .pickerStyle(.segmented)
            HStack {
                TextField("작업 폴더", text: $cwd).font(.body.monospaced())
                Menu("최근") {
                    ForEach(store.knownFolders, id: \.self) { f in
                        Button(f.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { cwd = f }
                    }
                }
                .fixedSize()
                Button("선택…") { pickFolder() }
            }
            if repo != nil {
                HStack {
                    Toggle("새 워크트리에서 시작", isOn: $useWorktree).font(.caption)
                    if useWorktree {
                        TextField("브랜치", text: Binding(get: { branch }, set: { branch = $0; branchEdited = true }))
                            .font(.caption.monospaced())
                    }
                }
                if useWorktree {
                    Text("~/.suhyeok/worktrees 에 새 브랜치로 체크아웃함. .worktreeinclude 에 적힌 파일은 복사됨.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle("권한 확인 없이 실행", isOn: Binding(
                get: { UserDefaults.standard.object(forKey: "skipPermissions") as? Bool ?? true },
                set: { UserDefaults.standard.set($0, forKey: "skipPermissions") }))
                .font(.caption)
            Text("첫 지시 (비워 두면 빈 세션으로 시작)").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $prompt)
                .font(.body)
                .frame(minHeight: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                if let failure { Text(failure).font(.caption).foregroundStyle(.red).lineLimit(3) }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(creating ? "워크트리 만드는 중…" : "시작") { begin() }
                .keyboardShortcut(.defaultAction)
                .disabled(!folderExists || creating)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task(id: cwd) {
            let dir = cwd
            repo = await Task.detached { Worktree.repoRoot(of: dir) }.value
        }
        .onChange(of: prompt) { if !branchEdited { branch = Worktree.defaultBranch(for: prompt) } }
    }

    private func begin() {
        guard useWorktree, repo != nil else {
            store.start(agent: agent, cwd: cwd, prompt: prompt)
            dismiss(); return
        }
        creating = true
        failure = nil
        let (dir, name) = (cwd, branch.trimmingCharacters(in: .whitespaces))
        Task {
            switch await Task.detached(operation: { Worktree.create(from: dir, branch: name) }).value {
            case .success(let path):
                store.start(agent: agent, cwd: path, prompt: prompt)
                dismiss()
            case .failure(let f):
                failure = f.message
                creating = false
            }
        }
    }

    private var folderExists: Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: cwd, isDirectory: &dir) && dir.boolValue
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: cwd)
        if panel.runModal() == .OK, let url = panel.url { cwd = url.path }
    }
}

/// Removes the managed checkout `path` is in; when git refuses (uncommitted changes), says so and keeps it.
/// Returns true when it was removed.
@MainActor @discardableResult
func removeWorktree(_ path: String) async -> Bool {
    guard let f = await Task.detached(operation: { Worktree.remove(path) }).value else { return true }
    let alert = NSAlert()
    alert.messageText = String(localized: "워크트리를 남겨 둠")
    alert.informativeText = String(localized: "커밋하지 않은 변경이 있으면 git이 지우지 않음. 브랜치는 그대로 남음.") + "\n\n" + f.message
    alert.runModal()
    return false
}

/// Checkouts under ~/.suhyeok/worktrees, with their branch and changes; ones no session uses can be removed.
struct WorktreesSheet: View {
    @ObservedObject var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [Worktree.Entry]?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("워크트리").font(.title2.bold())
            Text("삭제는 체크아웃 폴더만 지움. 브랜치와 커밋은 원본 저장소에 남음.").font(.caption).foregroundStyle(.secondary)
            if let entries {
                if entries.isEmpty {
                    Text("수혁이 만든 워크트리가 없음").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    List {
                        ForEach(Dictionary(grouping: entries, by: \.repo).sorted { $0.key < $1.key }, id: \.key) { repo, items in
                            Section(repo) { ForEach(items) { row($0) } }
                        }
                    }
                    .frame(minHeight: 240)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 80)
            }
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { await reload() }
    }

    private func row(_ e: Worktree.Entry) -> some View {
        let inUse = isInUse(e)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(e.branch ?? e.name).font(.body.monospaced())
                Text(e.branch == nil ? String(localized: "git 체크아웃이 아님")
                     : e.changes == 0 ? String(localized: "변경 없음") : String(localized: "커밋 안 된 변경 \(e.changes)개"))
                    .font(.caption).foregroundStyle(e.changes == 0 && e.branch != nil ? Color.secondary : Color.orange)
            }
            Spacer()
            if inUse { Text("사용 중").font(.caption).foregroundStyle(.secondary) }
            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: e.path)]) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("Finder에서 보기")
            Button(role: .destructive) {
                Task { await removeWorktree(e.path); await reload() }
            } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help(inUse ? String(localized: "세션을 먼저 종료") : String(localized: "워크트리 삭제"))
                .disabled(inUse || e.branch == nil)
        }
    }

    private func isInUse(_ e: Worktree.Entry) -> Bool {
        (store.hosted.map(\.cwd) + store.sessions.map(\.cwd)).contains { Worktree.checkout(containing: $0) == e.path }
    }

    private func reload() async {
        entries = await Task.detached { Worktree.all() }.value
    }
}

/// Pick sessions running in other terminals (cmux, Orca, tmux…) and continue them inside 수혁.
struct MigrationSheet: View {
    @ObservedObject var store: SessionStore
    var only: String? = nil  // preselect a single session
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []
    @State private var closeOriginal = true
    @State private var running = false
    @State private var results: [SessionStore.MigrationResult] = []

    private var candidates: [AgentSession] { store.sessions.filter { $0.hostedName == nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("수혁으로 옮기기").font(.title2.bold())
            Text("대화 기록 전체를 이어받아 수혁 안에서 계속함. 작업 중인 세션은 끊기지 않게 제외됨.")
                .font(.caption).foregroundStyle(.secondary)
            if results.isEmpty {
                List(candidates) { s in
                    let busy = s.activity == .working
                    Toggle(isOn: Binding(get: { picked.contains(s.id) },
                                         set: { if $0 { picked.insert(s.id) } else { picked.remove(s.id) } })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(store.agentName(for: s)) · \(s.name)").lineLimit(1)
                            Text("\(s.agent.rawValue) · \(s.project) · \(host(s))\(busy ? String(localized: " · 작업 중이라 제외") : "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(busy || s.conversationId == nil)
                }
                .frame(minHeight: 240)
                Toggle("원래 세션 종료 (/exit 전송 후 종료 확인) — 같은 대화를 두 곳에서 쓰지 않도록 권장", isOn: $closeOriginal)
            } else {
                List(results) { r in
                    Label(r.name + " — " + r.message, systemImage: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(r.ok ? Color.primary : Color.orange)
                }
                .frame(minHeight: 240)
            }
            HStack {
                if running { ProgressView().controlSize(.small); Text("옮기는 중…").font(.caption) }
                Spacer()
                Button(results.isEmpty ? "취소" : "닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
                if results.isEmpty {
                    Button("옮기기 (\(picked.count))") { run() }
                        .keyboardShortcut(.defaultAction).disabled(picked.isEmpty || running)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            let movable = candidates.filter { $0.activity != .working && $0.conversationId != nil }.map(\.id)
            picked = Set(only.map { [$0] } ?? movable).intersection(movable)
        }
    }

    private func host(_ s: AgentSession) -> String {
        guard let pid = s.pid else { return String(localized: "터미널 정보 없음") }
        let env = ProcessEnv.of(pid)
        if env["TMUX"] != nil { return "tmux" }
        if env["ORCA_TERMINAL_HANDLE"] != nil { return "Orca" }
        if env["CMUX_SURFACE_ID"] != nil { return "cmux" }
        return String(localized: "기타 터미널")
    }

    private func run() {
        running = true
        let targets = candidates.filter { picked.contains($0.id) }
        Task {
            results = await store.migrate(targets, closeOriginal: closeOriginal)
            running = false
        }
    }
}


/// Right-click menu for an agent, used on the world map and in the sidebar.
struct AgentMenu: View {
    @ObservedObject var store: SessionStore
    let session: AgentSession
    var openDialogue: (() -> Void)? = nil
    @Binding var ending: AgentSession?
    @Binding var migrating: AgentSession?

    var body: some View {
        if let openDialogue { Button("대화하기", action: openDialogue) }
        Button("터미널 보기") { store.selection = store.pane(for: session) }
        Divider()
        Button("클론으로 새 에이전트 만들기") { store.clone(session) }
            .disabled(session.conversationId == nil || !session.agent.canFork)
        Button("진행 요약 수정…") { store.editingSummary = session }
        Button("대화 새로 시작 (/clear)") { Task { await store.startOver(session) } }
            .disabled(!SessionInput.canSend(session) || session.agent != .claude)
        if session.hostedName == nil, session.conversationId != nil {
            Button("수혁으로 옮기기…") { migrating = session }
        }
        Divider()
        Button("세션 종료…", role: .destructive) { ending = session }
            .disabled(session.hostedName == nil && !SessionInput.canSend(session))
    }
}

extension View {
    /// Confirmation + result for ending a session from a context menu.
    func endSessionDialog(store: SessionStore, ending: Binding<AgentSession?>, migrating: Binding<AgentSession?>) -> some View {
        modifier(EndSessionDialog(store: store, ending: ending, migrating: migrating))
    }
}

struct EndSessionDialog: ViewModifier {
    @ObservedObject var store: SessionStore
    @Binding var ending: AgentSession?
    @Binding var migrating: AgentSession?
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog("\(ending.map { store.agentName(for: $0) } ?? "")의 세션을 종료할까요?",
                                isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } }),
                                presenting: ending) { s in
                Button("종료", role: .destructive) {
                    Task { failure = await store.end(s) }
                }
                if Worktree.isManaged(s.cwd) {
                    Button("종료하고 워크트리 정리", role: .destructive) {
                        Task {
                            failure = await store.end(s)
                            if failure == nil { await removeWorktree(s.cwd) }
                        }
                    }
                }
            } message: { s in
                Text("\(s.name)\n에이전트에 \(s.agent.quitCommand)를 보내 정상 종료함. 대화 기록은 남아 '최근 대화'에서 이어서 열 수 있음.")
            }
            .alert("세션을 끝내지 못함", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("확인") { failure = nil }
            } message: { Text(failure ?? "") }
            .sheet(item: $migrating) { s in MigrationSheet(store: store, only: s.id) }
            .sheet(item: $store.editingSummary) { s in SummarySheet(store: store, session: s) }
    }
}


/// Edit the one-line progress summary shown for an agent (hover card, status card, sidebar, dialogue).
struct SummarySheet: View {
    @ObservedObject var store: SessionStore
    let session: AgentSession
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(store.agentName(for: session))의 진행 요약").font(.title3.bold())
            if let g = session.generatedName ?? Optional(session.name) {
                Text("자동 제목: \(g)").font(.caption).foregroundStyle(.secondary)
            }
            TextField("예: 결함 시각화 2차 — 리뷰 반영 중", text: $text, axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Button("자동 제목으로 되돌리기") { text = ""; save() }
                    .disabled(store.summary(for: session) == nil)
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { text = store.summary(for: session) ?? "" }
    }

    private func save() {
        store.setSummary(text, for: session)
        dismiss()
    }
}

/// The shared terminal under every pane, like an editor's integrated terminal.
struct BottomTerminal: View {
    @ObservedObject var store: SessionStore
    /// Leaves room for the pane above.
    let maxHeight: CGFloat
    @AppStorage("terminalPanelHeight") private var height: Double = 260
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 0) {
            // Drag handle on the top edge, like an editor's terminal.
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
                .padding(.vertical, 3).contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        let start = dragStart ?? height
                        dragStart = start
                        height = min(max(start - g.translation.height, 120), max(maxHeight, 120))
                    }
                    .onEnded { _ in dragStart = nil })
            HStack(spacing: 8) {
                Label("터미널", systemImage: "terminal").font(.caption.bold())
                Text((store.hosted.first { $0.name == TmuxEngine.panelName }?.cwd ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { store.terminalPanelOpen = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("닫기 (⌘`)")
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            Divider()
            EmbeddedTerminal(name: TmuxEngine.panelName).id(TmuxEngine.panelName)
        }
        .frame(height: min(max(height, 120), max(maxHeight, 120)))
    }
}

/// ⌘` toggles the terminal panel. Matched by key code, since Korean input turns the backtick key into ₩.
enum TerminalPanelKey {
    private static var monitor: Any?

    @MainActor static func install(_ store: SessionStore) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.keyCode == 50, e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return e }
            MainActor.assumeIsolated { store.toggleTerminalPanel() }
            return nil
        }
    }
}


/// After a restart: the agents that were open last time, with one button to continue them all.
struct ClosedSessionsOffer: View {
    let entries: [SessionRestore.Entry]
    let reopening: Bool
    let onReopen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("지난번 세션 \(entries.count)개가 닫혀 있음", systemImage: "arrow.counterclockwise")
                .font(.callout.bold())
            ForEach(entries.prefix(6)) { e in
                Text("\(e.agent) · \(e.title) — \(Worktree.project(of: e.cwd))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if entries.count > 6 {
                Text("외 \(entries.count - 6)개").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(reopening ? "여는 중…" : "모두 다시 열기", action: onReopen).disabled(reopening)
                if reopening { ProgressView().controlSize(.mini) }
                Spacer()
                Button("닫기", action: onDismiss).buttonStyle(.borderless).disabled(reopening)
                    .help("다시 열지 않음 — 대화는 '최근 대화'에 남아 있음")
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}


/// The line between two parts of a view, moved by dragging. It sizes the part after it: `value` grows as the
/// line moves toward the start (left, or up), by `scale` per point.
struct DragDivider: View {
    /// .horizontal: the parts sit side by side (a vertical line).
    let axis: Axis
    @Binding var value: Double
    let range: ClosedRange<Double>
    var scale = 1.0
    @State private var start: Double?

    var body: some View {
        let sideBySide = axis == .horizontal
        Rectangle().fill(Color(nsColor: .separatorColor))
            .frame(width: sideBySide ? 1 : nil, height: sideBySide ? nil : 1)
            .padding(sideBySide ? .horizontal : .vertical, 2)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { (sideBySide ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    let from = start ?? value
                    start = from
                    let moved = sideBySide ? g.translation.width : g.translation.height
                    value = min(max(from - moved * scale, range.lowerBound), range.upperBound)
                }
                .onEnded { _ in start = nil })
    }
}
