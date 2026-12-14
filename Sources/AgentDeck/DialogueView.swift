import CoreImage
import SwiftUI

/// Light or dark for the whole app; set in Settings (⌘,). Screens drawn as the game world stay dark either way.
enum AppAppearance: String, CaseIterable {
    case system, light, dark
    static let storageKey = "appearance"
    var label: String {
        [.system: String(localized: "시스템 설정 따름"), .light: String(localized: "라이트"), .dark: String(localized: "다크")][self]!
    }

    static var current: AppAppearance {
        UserDefaults.standard.string(forKey: storageKey).flatMap(AppAppearance.init) ?? .dark
    }

    func apply() {
        NSApplication.shared.appearance = self == .system ? nil : NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }
}

/// How a session opens by default; set in Settings (⌘,).
enum OpenMode: String, CaseIterable {
    case dialogue, terminal
    var label: String { self == .dialogue ? String(localized: "대화창") : String(localized: "터미널") }
    static let storageKey = "openMode"
}

struct SettingsView: View {
    @AppStorage(OpenMode.storageKey) private var openMode = OpenMode.dialogue.rawValue
    @AppStorage("skipPermissions") private var skipPermissions = true
    @AppStorage(Persona.enabledKey) private var characterTone = true
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.dark.rawValue
    @EnvironmentObject private var store: SessionStore
    @State private var reopening = false
    @State private var reopenResult: String?

    var body: some View {
        Form {
            Picker("화면 모드", selection: $appearance) {
                ForEach(AppAppearance.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .onChange(of: appearance) { _, v in AppAppearance(rawValue: v)?.apply() }
            Divider()
            Toggle("에이전트를 권한 확인 없이 실행", isOn: $skipPermissions)
            Text("Claude·Antigravity: --dangerously-skip-permissions · Codex: --dangerously-bypass-approvals-and-sandbox\n새로 만들기·이어서 열기·클론에 적용됨. 에이전트가 묻지 않고 파일 수정·명령 실행을 하므로 믿는 폴더에서만 켤 것.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(reopening ? "다시 여는 중…" : "실행 중인 수혁 세션에 지금 적용") {
                    reopening = true
                    Task {
                        let r = await store.reopenForPermissionSetting()
                        reopenResult = r.isEmpty ? String(localized: "바꿀 세션 없음")
                            : String(localized: "\(r.filter(\.ok).count)개 다시 열림, \(r.filter { !$0.ok }.count)개 건너뜀")
                        reopening = false
                    }
                }
                .disabled(reopening)
                if let reopenResult { Text(reopenResult).font(.caption).foregroundStyle(.secondary) }
            }
            Text("대화는 그대로 이어서 열림. 작업 중이거나 입력칸에 보내지 않은 글이 있는 세션은 건너뜀.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle("캐릭터 말투로 대답", isOn: $characterTone)
            Text("수혁이 띄우는 세션에 캐릭터 말투 지시를 덧붙임 (Claude: --append-system-prompt · Codex: developer_instructions; Antigravity는 지시를 넣을 방법이 없어 제외). 코드·커밋·파일 내용에는 쓰지 않게 지시함. 새로 만들기·이어서 열기·클론부터 적용됨.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            WakeWordSettings()
            Divider()
            NotificationSettings()
            Divider()
            MobileSettings()
            Divider()
            FeedbackSettings()
            Divider()
            Picker("세션 여는 방식", selection: $openMode) {
                ForEach(OpenMode.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.radioGroup)
            Text("대화창: 에이전트와 RPG 대화하듯 질문·답을 주고받음. 권한 확인 같은 메뉴는 아래 빠른 키로 답함.\n터미널: 에이전트 TUI를 그대로 조작.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// RPG-style conversation with one agent: portrait, alternating messages, an input line and quick keys.
struct DialogueView: View {
    @ObservedObject var store: SessionStore
    let sessionId: String
    var onClose: (() -> Void)? = nil
    var onTerminal: (() -> Void)? = nil
    /// Items to show before the first poll (offscreen snapshots render a single frame).
    var preload: [ChatItem] = []
    /// Side-panel size; nil when the view fills a page and has no size switch.
    var large: Bool? = nil
    var onToggleSize: (() -> Void)? = nil
    /// PIP mode: dragging the header moves the window.
    var onHeaderDrag: ((CGSize) -> Void)? = nil
    var onHeaderDragEnd: ((CGSize) -> Void)? = nil

    @State private var loaded: [ChatItem]?
    /// How many of the newest messages are drawn.
    @State private var shown = 40
    private var items: [ChatItem] { loaded ?? preload }
    @State private var draft = ""
    /// What was last sent from this window (↑ brings it back).
    @State private var sentHere: String?
    /// When it was sent, and the send itself (paste, then Enter). An Esc waits for the send so it never lands
    /// between the paste and the Enter.
    @State private var sentAt: Date?
    @State private var sending: Task<Bool, Never>?
    @State private var screen: String?
    @State private var menu: TerminalMenu?
    /// The menu last answered here; the screen keeps showing it until the TUI redraws, so it is not shown again.
    @State private var answeredMenu: (menu: TerminalMenu, at: Date)?
    /// Screen reads in a row that found no menu while one is shown; one bad read does not hide it.
    @State private var menuMisses = 0
    /// The menu's "Type something" row the user opened, and what they are typing for it.
    @State private var freeTextRow: Int?
    @State private var freeText = ""
    /// Sent from here but not yet in the log; shown right away so the message never seems lost.
    @State private var pending: [Pending] = []
    /// Whether the end of the conversation is on screen. While reading older messages, new ones do not
    /// pull the view down; a "새 메시지" button appears instead.
    @State private var atBottom = true
    @State private var unseen = 0
    @StateObject private var dictation = Dictation()
    @ObservedObject private var speaker = Speaker.shared
    @AppStorage("readReplies") private var readReplies = false
    @State private var lastSpokenCount: Int?
    @State private var live: LiveReply?
    @State private var showScreen = false
    /// A Claude Code panel (/status, /config …) is open, read from the registry each poll (the store refreshes every 3 s).
    @State private var panelOpen = false
    /// The screen was opened by a slash command or key button, not the toggle; the next plain message closes it.
    @State private var screenAuto = false
    @State private var notice: String?
    @FocusState private var focused: Bool
    /// Long pastes, images and files in the draft, as tokens.
    @State private var attachments = Attachments()
    @State private var usage: UsageInfo?
    @State private var dropTargeted = false

    private var session: AgentSession? { store.sessions.first { $0.id == sessionId } }

    var body: some View {
        if let s = session {
            HStack(alignment: .top, spacing: 0) {
                if large != false { portrait(s) }  // small panel: the avatar moves into the header
                VStack(spacing: 0) {
                    header(s)
                    conversation(s)
                        .overlay { if let doing = store.working[s.id] { workingBadge(doing) } }
                        .overlay(alignment: .topTrailing) {
                            if s.agent == .claude, let id = s.conversationId {
                                ActionItemsCard(conversationId: id).id(id).padding(.top, 8).padding(.trailing, 14)
                            }
                        }
                    if panelOpen, let name = s.hostedName { panelTerminal(name) } else if showScreen { screenPreview }
                    inputBar(s)
                }
            }
            .background { ZStack { Color(red: 0.07, green: 0.10, blue: 0.22); Backdrop() } }
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 0.85, green: 0.68, blue: 0.25), lineWidth: 3))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .environment(\.colorScheme, .dark)
            .environment(\.openURL, FileLinks.openAction)  // ⌘-click on paths anywhere in the panel
            // /clear starts a new conversation (and log file) in the same process, so key by both.
            .task(id: "\(sessionId)|\(s.conversationId ?? "")") { await poll(s) }
            .task(id: sessionId) { await pollUsage() }
            // Files and images dropped anywhere on the dialogue go into the draft as tokens.
            .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
                guard SessionInput.canSend(s) else { return false }
                Attachments.dropped(providers) { add in
                    if let token = add(&attachments) { draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + token + " " }
                    focused = true
                }
                return true
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.85, green: 0.68, blue: 0.25).opacity(0.15))
                        .overlay(Label("놓으면 지시에 첨부", systemImage: "paperclip").font(.title3.bold()))
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: dictation.text) { _, t in if dictation.listening || !t.isEmpty { draft = t } }
            .onAppear { focused = true }
        } else {
            Text("종료된 세션").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: pieces

    private func portrait(_ s: AgentSession) -> some View {
        VStack(spacing: 8) {
            if let c = store.character(for: s), let img = Art.image("portraits/\(c.id)") ?? Art.image("sprites/\(c.id)") {
                Image(nsImage: img).resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text(store.agentName(for: s)).font(.title3.bold()).foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
            HStack(spacing: 5) {
                Circle().fill(s.activity.color).frame(width: 8, height: 8)
                Text(s.activity.label).font(.caption)
            }
            if let a = s.action, s.activity == .working {
                Text(a.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.center)
            }
            let partners = store.partners(of: s)
            if partners.count == 1 { partnerDuo(partners[0]) } else if partners.count > 1 { partnerGroup(partners) }
            Spacer()
        }
        .frame(width: large == true ? 150 : 190)
        .padding(14)
        .background(Color.black.opacity(0.25))
    }

    /// One partner: a face-to-face pair — the partner's portrait under ours, mirrored to face up at it.
    private func partnerDuo(_ p: AgentSession) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Rectangle().fill(TalkChip.tint.opacity(0.5)).frame(height: 1)
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.caption)
                Rectangle().fill(TalkChip.tint.opacity(0.5)).frame(height: 1)
            }
            .foregroundStyle(TalkChip.tint)
            .padding(.top, 10)
            if let c = store.character(for: p), let img = Art.image("portraits/\(c.id)") ?? Art.image("sprites/\(c.id)") {
                Image(nsImage: img).resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                    .scaleEffect(x: -1, y: 1)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(TalkChip.tint.opacity(0.8), lineWidth: 1.5))
                    .padding(.horizontal, 14)
            }
            Text(store.agentName(for: p)).font(.callout.bold()).foregroundStyle(TalkChip.tint)
            HStack(spacing: 5) {
                Circle().fill(p.activity.color).frame(width: 7, height: 7)
                Text("\(p.agent.rawValue) · \(p.activity.label)").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .help("\(store.agentName(for: p))와 대화 중")
    }

    /// Several partners: a round table of small figures instead of one face, so a group reads differently at a glance.
    private func partnerGroup(_ ps: [AgentSession]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(ps.count)명과 대화 중", systemImage: "person.3.fill").font(.caption.bold()).foregroundStyle(TalkChip.tint)
                .padding(.top, 10)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 6) {
                ForEach(ps.prefix(9)) { p in
                    VStack(spacing: 2) {
                        ZStack(alignment: .bottomTrailing) {
                            if let c = store.character(for: p), let img = Art.image("sprites/\(c.id)") {
                                Image(nsImage: img).resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                            }
                            Circle().fill(p.activity.color).frame(width: 7, height: 7)
                        }
                        .frame(width: 36, height: 36)
                        .padding(3)
                        .background(TalkChip.tint.opacity(0.12), in: Circle())
                        .overlay(Circle().stroke(TalkChip.tint.opacity(0.6), lineWidth: 1))
                        Text(store.agentName(for: p)).font(.system(size: 9.5, weight: .semibold)).lineLimit(1)
                    }
                    .help("\(store.agentName(for: p)) · \(p.agent.rawValue) · \(p.activity.label)")
                }
            }
            if ps.count > 9 { Text("외 \(ps.count - 9)명").font(.caption2).foregroundStyle(.secondary) }
        }
    }

    private func header(_ s: AgentSession) -> some View {
        HStack {
            if large == false {
                if let c = store.character(for: s), let img = Art.image("sprites/\(c.id)") {
                    Image(nsImage: img).resizable().interpolation(.none).aspectRatio(contentMode: .fit).frame(height: 30)
                }
                Text(store.agentName(for: s)).font(.headline).foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
                Circle().fill(s.activity.color).frame(width: 7, height: 7)
            }
            Text(s.name).font(.headline).lineLimit(1)
            if large != false { Text(s.project).font(.caption.monospaced()).foregroundStyle(.secondary) }
            Spacer()
            if let large, let onToggleSize {
                Button(action: onToggleSize) {
                    Image(systemName: large ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.borderless).help(large ? "작게 보기" : "크게 보기 (화면 절반)")
            }
            if s.agent == .claude, SessionInput.canSend(s) {
                Button("새 대화 (/clear)") { Task { await store.startOver(s) } }
                    .controlSize(.small)
                    .disabled(store.working[s.id] != nil)
                    .help("이 에이전트의 대화를 비우고 새로 시작 — 이전 대화는 '최근 대화'에서 다시 열 수 있음")
            }
            if let onTerminal { Button("터미널로", action: onTerminal).controlSize(.small) }
            if let onClose {
                // While the agent works, Esc interrupts it (as in its own terminal) instead of closing the dialogue.
                Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.borderless)
                    .keyboardShortcut(working(s) ? nil : .cancelAction)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color.black.opacity(0.2))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { onHeaderDrag?($0.translation) }
            .onEnded { onHeaderDragEnd?($0.translation) })
        .onHover { inside in
            guard onHeaderDrag != nil else { return }
            if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
        }
    }

    private func conversation(_ s: AgentSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // A plain VStack: a LazyVStack opened at the bottom anchor can stay blank until scrolled,
                // which looked like an empty conversation. Only the recent part is drawn, so this stays cheap.
                VStack(alignment: .leading, spacing: 10) {
                    if loaded == nil && preload.isEmpty {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("대화 기록 불러오는 중…") }
                            .font(.caption).foregroundStyle(.secondary)
                    } else if items.isEmpty {
                        Text("아직 주고받은 대화가 없음")  // also right after /clear, before the new log file exists
                            .font(.caption).foregroundStyle(.secondary)
                    } else if items.count > shown {
                        // Bubbles with tables and code are slow to lay out, so the chat opens with the newest few.
                        Button("이전 대화 더 보기 (\(items.count - shown)개 더 있음)") { shown += 80 }
                            .font(.caption2).buttonStyle(.link)
                    }
                    ForEach(items.suffix(shown)) { item in bubble(item, s) }
                    ForEach(pending) { p in pendingBubble(p) }
                    if let live { liveBubble(live, s) }
                    if panelOpen {
                        if s.hostedName == nil { panelCard(s) }  // hosted sessions show the panel in their own terminal below
                    } else if let menu { menuCard(menu, s) }
                    Color.clear.frame(height: 1).id("end")
                        .background(GeometryReader { g in
                            Color.clear.preference(key: EndOffset.self, value: g.frame(in: .named("chat")).maxY)
                        })
                }
                .padding(14)
                .environment(\.openURL, FileLinks.openAction)
            }
            .coordinateSpace(name: "chat")
            .background(GeometryReader { g in Color.clear.preference(key: ViewportHeight.self, value: g.size.height) })
            .modifier(AtBottomTracker { bottom in atBottom = bottom; if bottom { unseen = 0 } })
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        unseen = 0
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
                    } label: {
                        Label(unseen > 0 ? "새 메시지 \(unseen)개" : "맨 아래로", systemImage: "arrow.down")
                            .font(.caption.bold())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color(red: 0.85, green: 0.68, blue: 0.25), in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                }
            }
            // Open at the newest message and stay there as new ones arrive.
            .defaultScrollAnchor(.bottom)
            // The newest id, not the count: a long log keeps only its last entries, so the count stops growing.
            .onChange(of: items.last?.id) { old, new in
                // The first load arrives after the view opened: keep pinning to the bottom while bubbles
                // (markdown, tables, diagrams) finish measuring, so the newest progress is what you see.
                if old == nil { settleAtBottom(proxy) } else { follow(proxy, new: (new ?? 0) - (old ?? 0)) }
            }
            .onChange(of: sessionId) { shown = 40; settleAtBottom(proxy) }
            .onChange(of: live) { follow(proxy, new: 0) }
            .onChange(of: pending.count) { proxy.scrollTo("end", anchor: .bottom) }  // you just sent it: always show
            .onChange(of: menu) { _, m in if m != nil { proxy.scrollTo("end", anchor: .bottom) } }  // a question needs you
            .onAppear { settleAtBottom(proxy) }
        }
    }

    /// Follow new content only when already at the bottom; otherwise count it for the button.
    private func follow(_ proxy: ScrollViewProxy, new: Int) {
        if atBottom { proxy.scrollTo("end", anchor: .bottom) } else { unseen += max(new, 0) }
    }

    /// Scroll to the end now and again as late layout (markdown, mermaid, images) changes the height.
    private func settleAtBottom(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("end", anchor: .bottom)
        for delay in [0.1, 0.3, 0.6, 1.0, 1.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    @ViewBuilder private func bubble(_ item: ChatItem, _ s: AgentSession) -> some View {
        switch item.role {
        case .me:
            if let m = AgentMail.parse(item.text) { incoming(m, s) } else {
            HStack {
                Spacer(minLength: 60)
                Text(FileLinks.link(AttributedString(Self.short(item.text)), cwd: s.cwd)).textSelection(.enabled)
                    .padding(10)
                    .background(Color(red: 0.55, green: 0.42, blue: 0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            }
        case .agent:
            VStack(alignment: .leading, spacing: 3) {
                Text(store.agentName(for: s)).font(.caption.bold()).foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
                MarkdownView(text: item.text, cwd: s.cwd).textSelection(.enabled)
                    .padding(10)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(.trailing, 60)
        case .tool:
            Label { Text(FileLinks.link(AttributedString(item.text), cwd: s.cwd)) } icon: { Image(systemName: "hammer") }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
        case .result:
            EmptyView()  // outputs stay in the terminal view; the chat shows only what was done
        }
    }

    /// A message another agent sent with `--msg`: from the left with the sender's face, not as the user's own words.
    private func incoming(_ m: AgentMail.Received, _ s: AgentSession) -> some View {
        let sender = store.sessions.first { $0.id == m.fromId }
        return HStack(alignment: .top, spacing: 8) {
            Group {
                if let p = sender, let c = store.character(for: p), let img = Art.image("sprites/\(c.id)") {
                    Image(nsImage: img).resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "person.crop.circle").resizable().foregroundStyle(.secondary)
                }
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(m.fromName).font(.caption.bold()).foregroundStyle(TalkChip.tint)
                    Text(m.toNames.count > 1 ? "→ " + m.toNames.joined(separator: ", ") : "→ " + store.agentName(for: s))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                MarkdownView(text: Self.short(m.body), cwd: s.cwd).textSelection(.enabled)
                    .padding(10)
                    .background(TalkChip.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(TalkChip.tint.opacity(0.5), lineWidth: 1))
            }
        }
        .padding(.trailing, 60)
    }

    /// Common Claude Code prompts in Korean; anything else (and everything in an English UI) is shown as written.
    nonisolated static func translate(_ q: String) -> String {
        if L10n.english { return q }
        let known = ["Do you want to proceed?": "이대로 진행할까요?",
                     "Do you want to make this edit": "이 파일을 수정할까요?",
                     "Do you want to create": "이 파일을 만들까요?",
                     "Do you want to allow": "허용할까요?"]
        for (en, ko) in known where q.hasPrefix(en) { return ko + " — " + q }
        return q
    }

    /// A pasted wall of text makes a heavy bubble; show its start and how much more there is.
    static func short(_ text: String) -> String {
        let limit = 1500
        return text.count <= limit ? text : String(text.prefix(limit)) + "\n… " + String(localized: "(\(text.count - limit)자 더)")
    }

    struct Pending: Identifiable, Equatable {
        let id = UUID()
        /// As typed, with attachment tokens.
        let text: String
        /// As sent, tokens expanded; this is what the log will hold.
        var sent: String = ""
        var failed = false
    }

    /// Covers the conversation while an action (/clear, clone, end) is on its way, so the old log does not look current.
    private func workingBadge(_ label: String) -> some View {
        ZStack {
            Color.black.opacity(0.45)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(label).font(.callout.bold())
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color.black.opacity(0.6), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(red: 0.85, green: 0.68, blue: 0.25), lineWidth: 1.5))
        }
    }

    private func pendingBubble(_ p: Pending) -> some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 3) {
                Text(p.text).textSelection(.enabled)
                    .padding(10)
                    .background(Color(red: 0.55, green: 0.42, blue: 0.12).opacity(p.failed ? 0.35 : 0.6),
                                in: RoundedRectangle(cornerRadius: 10))
                Text(p.failed ? "전달 실패" : "전달 중…").font(.caption2)
                    .foregroundStyle(p.failed ? Color.orange : Color.secondary)
            }
        }
    }

    /// The reply as it is being written, read from the terminal screen (the log only gets finished messages).
    @ViewBuilder private func liveBubble(_ l: LiveReply, _ s: AgentSession) -> some View {
        if !l.raw.isEmpty { liveTerminal(l, s) } else { liveText(l, s) }
    }

    /// While the agent works: the turn exactly as its terminal shows it (tool calls, output, text being written).
    private func liveTerminal(_ l: LiveReply, _ s: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(store.agentName(for: s)).font(.caption.bold()).foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
                ProgressView().controlSize(.mini)
                Text(l.status ?? String(localized: "작업 중")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(FileLinks.link(AttributedString(l.raw), cwd: s.cwd))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(white: 0.9))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.35), lineWidth: 1))
        }
    }

    private func liveText(_ l: LiveReply, _ s: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(store.agentName(for: s)).font(.caption.bold()).foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
                if let st = l.status {
                    ProgressView().controlSize(.mini)
                    Text(st).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if !l.text.isEmpty {
                (Text(FileLinks.link(markdown(l.text), cwd: s.cwd)) + Text(" ▍").foregroundColor(Color(red: 1, green: 0.85, blue: 0.4)))
                    .textSelection(.enabled)
                    .padding(10)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            }
        }
        .padding(.trailing, 60)
    }

    /// The agent is asking to pick one option (permission prompt, question): clickable choices.
    private func menuCard(_ m: TerminalMenu, _ s: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(m.question.map(Self.translate) ?? String(localized: "선택해 주세요"), systemImage: "list.bullet.circle.fill").font(.callout.bold())
                .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
            if let c = m.context {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(FileLinks.link(AttributedString(c), cwd: s.cwd)).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                        .fixedSize().padding(8)
                }
                .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            }
            ForEach(Array(m.options.enumerated()), id: \.offset) { i, o in
                Button {
                    if m.isFreeText(i) { freeTextRow = i; freeText = ""; return }
                    dismiss(m)
                    Task.detached { _ = SessionInput.choose(s, menu: m, index: i) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(i + 1). \(o.label)").fontWeight(i == m.selected ? .semibold : .regular)
                        if let d = o.detail { Text(d).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.white.opacity(i == m.selected ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(!SessionInput.canSend(s))
                if freeTextRow == i && m.isFreeText(i) {
                    HStack {
                        TextField("직접 입력", text: $freeText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { answerFreeText(m, i, s) }
                        Button("보내기") { answerFreeText(m, i, s) }
                            .disabled(freeText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            Button("취소 (Esc)") { dismiss(m); Task.detached { _ = SessionInput.press(s, .escape) } }
                .buttonStyle(.borderless).font(.caption)
        }
        .padding(10)
        .background(Color(red: 0.2, green: 0.16, blue: 0.05).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(red: 0.85, green: 0.68, blue: 0.25), lineWidth: 1.5))
        .padding(.trailing, 40)
    }

    /// A Claude Code panel (/status, /config …) is open in the terminal and would take what is typed here;
    /// sending closes it first (SessionInput.send).
    private func panelCard(_ s: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("터미널에 창이 열려 있음 (/status, /config 등)", systemImage: "macwindow").font(.callout.bold())
                .foregroundStyle(Color(red: 1, green: 0.85, blue: 0.4))
            Text("보내면 이 창을 먼저 닫고 보냄").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("닫기 (Esc)") { Task.detached { SessionInput.closePanel(s) } }
                if !showScreen { Button("화면 보기") { openScreen() } }
            }
            .controlSize(.small)
            .disabled(!SessionInput.canSend(s))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 0.2, green: 0.16, blue: 0.05).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(red: 0.85, green: 0.68, blue: 0.25), lineWidth: 1.5))
        .padding(.trailing, 40)
    }

    private func answerFreeText(_ m: TerminalMenu, _ i: Int, _ s: AgentSession) {
        let text = freeText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        freeTextRow = nil; freeText = ""; dismiss(m)
        Task.detached { _ = SessionInput.answer(s, menu: m, index: i, text: text) }
    }

    private func dismiss(_ m: TerminalMenu) {
        menu = nil; menuMisses = 0
        answeredMenu = (m, Date())
    }

    /// The menu to show after a screen read, without flicker: the one just answered stays hidden for a few seconds
    /// (a read in flight or a slow redraw still shows it), and a shown menu needs two empty reads to go away.
    private func steadyMenu(_ found: TerminalMenu?) -> TerminalMenu? {
        if let f = found, let a = answeredMenu, Date().timeIntervalSince(a.at) < 3,
           f.options == a.menu.options, f.question == a.menu.question { return nil }
        if found == nil, let shown = menu, menuMisses < 1 { menuMisses += 1; return shown }
        menuMisses = 0
        return found
    }

    /// The session's own terminal while a panel is open, so keys work in it as they do there:
    /// Tab between tabs, arrows, typing to filter, Esc to close.
    private func panelTerminal(_ name: String) -> some View {
        EmbeddedTerminal(name: name).id(name)
            .frame(height: large == false ? 300 : 420)
    }

    private var screenPreview: some View {
        ScrollView {
            Text(FileLinks.link(AttributedString(screen ?? String(localized: "화면을 읽을 수 없는 터미널")), cwd: session?.cwd))
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)  // also what lets ⌘-hover find the link under the pointer
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .frame(height: 150)
        .background(Color.black.opacity(0.5))
    }

    private func inputBar(_ s: AgentSession) -> some View {
        let canSend = SessionInput.canSend(s)
        return VStack(alignment: .leading, spacing: 6) {
            // Subagents run inside this agent and have no conversation of their own here: say what each is doing.
            // Capped so a wide fan-out does not push the conversation away.
            ForEach(s.subagents.prefix(3)) { w in SubagentRow(work: w) }
            if s.subagents.count > 3 {
                Text("ㄴ 서브에이전트 \(s.subagents.count - 3)개 더").font(.caption).foregroundStyle(.secondary).padding(.leading, 12)
            }
            if let notice { Text(LocalizedStringKey(notice)).font(.caption).foregroundStyle(.orange) }  // markdown: feedback links
            if let e = dictation.error { Text(e).font(.caption).foregroundStyle(.orange) }
            if dictation.listening {
                Label("듣는 중… 말을 마치면 마이크를 다시 눌러 멈춤", systemImage: "waveform")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(canSend ? "\(store.agentName(for: s))에게 지시하기 (Enter로 보내기 · Shift+Enter 줄바꿈)" : "이 터미널은 입력을 보낼 수 없음 — 보기만 가능",
                          text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.plain)
                    .padding(8)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .background(PasteCatcher { pb in attachments.paste(pb) })
                    .focused($focused)
                    .disabled(!canSend)
                    .onSubmit { submit(s) }
                    // Shift+Enter breaks the line at the cursor instead of sending.
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.contains(.shift) else { return .ignored }
                        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
                        return .handled
                    }
                    // As in Claude Code and Codex: Esc stops the running turn, ↑ in an empty box brings back the
                    // last instruction to fix and send again.
                    .onKeyPress(.escape) {
                        guard working(s) else { return .ignored }
                        interrupt(s); return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard draft.isEmpty, let last = lastInstruction else { return .ignored }
                        draft = last; return .handled
                    }
                if working(s) {
                    Button(role: .destructive) { interrupt(s) } label: { Label("중단", systemImage: "stop.fill") }
                        .help("지금 하는 작업을 멈춤 (Esc). 멈춘 뒤 ↑로 마지막 지시를 불러와 고쳐 보낼 수 있음")
                        .tint(.red)
                        .disabled(!canSend)
                }
                Button {
                    if let token = attachments.choose() { draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + token + " " }
                    focused = true
                } label: { Image(systemName: "paperclip") }
                    .help("파일·이미지 첨부 — 붙여넣기(⌘V)나 끌어 놓기도 됨")
                    .disabled(!canSend)
                Button { dictation.toggle() } label: {
                    Image(systemName: dictation.listening ? "mic.fill" : "mic")
                        .foregroundStyle(dictation.listening ? Color.red : Color.primary)
                }
                .help(dictation.listening ? "받아쓰기 멈춤" : "말로 지시하기 (⌘D)")
                .keyboardShortcut("d")
                .disabled(!canSend)
                Button("보내기") { submit(s) }.disabled(!canSend || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack(spacing: 4) {
                // Keys act on what the terminal shows: offer them only while a menu is up or the screen is open.
                if menu != nil || showScreen {
                    ForEach(SessionInput.Key.allCases, id: \.self) { key in
                        Button(key.label) { press(s, key) }.controlSize(.small).disabled(!canSend)
                    }
                }
                Spacer()
                if s.agent == .codex {
                    // Codex has its own realtime voice conversation (/voice); its helper uses this Mac's mic and speaker.
                    Button { Task.detached { _ = SessionInput.send(s, text: "/voice") } } label: {
                        Label("Codex 음성 대화", systemImage: "waveform.circle")
                    }
                    .controlSize(.small).disabled(!canSend)
                    Button("음성 끝내기") { Task.detached { _ = SessionInput.send(s, text: "/voice stop") } }
                        .controlSize(.small).disabled(!canSend)
                }
                Toggle(isOn: $readReplies) { Label("답변 읽어 주기", systemImage: readReplies ? "speaker.wave.2.fill" : "speaker.slash") }
                    .toggleStyle(.button).controlSize(.small)
                if speaker.speaking { Button("그만 읽기") { speaker.stop() }.controlSize(.small) }
                Toggle("화면 보기", isOn: Binding(get: { showScreen }, set: { showScreen = $0; screenAuto = false }))
                    .toggleStyle(.button).controlSize(.small)
            }
            if let usage { UsageLine(info: usage) }
        }
        .padding(12)
        .background(Color.black.opacity(0.2))
    }

    // MARK: actions

    /// The last instruction sent, from this window or the log, for ↑ to bring back.
    private var lastInstruction: String? {
        // Spoken commands carry 수혁's note for the agent (WakeWord.voiceNote); bring back only what was said.
        (sentHere ?? items.last { $0.role == .me && !$0.text.hasPrefix("/") }?.text)?
            .components(separatedBy: "\n\n(수혁 음성 지시").first
    }

    /// Whether the agent is on a turn. The registry shows a sent instruction as busy only after the store's next
    /// refresh (every 3 s), so until the session has updated since the send, it counts as working.
    private func working(_ s: AgentSession) -> Bool {
        if s.status == .busy { return true }
        guard let sentAt, -sentAt.timeIntervalSinceNow < 10 else { return false }
        return (s.updatedAt ?? .distantPast) < sentAt
    }

    /// Esc stops the agent's current turn, as pressing it in the agent's own terminal does.
    private func interrupt(_ s: AgentSession) {
        notice = String(localized: "중단함 — ↑로 마지막 지시를 불러와 고쳐 보낼 수 있음")
        let send = sending
        Task.detached {
            _ = await send?.value
            _ = SessionInput.press(s, .escape)
        }
    }

    private func submit(_ s: AgentSession) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let report = Feedback.command(text) {
            guard !report.isEmpty else { notice = String(localized: "/피드백 뒤에 내용을 적어 주세요"); return }
            draft = ""
            notice = String(localized: "피드백 보내는 중…")
            Task {
                do {
                    let url = try await Feedback.send(report, agent: s.agent).absoluteString
                    notice = String(localized: "피드백 등록됨 — [GitHub에서 보기](\(url))")
                }
                catch { draft = text; notice = String(localized: "피드백 보내지 못함 — \(error.localizedDescription)") }
            }
            return
        }
        draft = ""
        if text == "/clear", s.agent == .claude { Task { await store.startOver(s) }; return }
        sentHere = text
        // Slash commands (/usage, /model, /status …) answer in a panel on the terminal screen, not in the log.
        if text.hasPrefix("/") { openScreen() } else if screenAuto { showScreen = false; screenAuto = false }
        let full = attachments.expand(text)
        let p = Pending(text: text, sent: full)
        pending.append(p)
        let blockedByMenu = menu != nil
        let closesPanel = panelOpen
        // Codex does not log slash commands (0.167: /status leaves nothing in the rollout) and they start no turn,
        // so the bubble would wait for the log forever and the agent would look busy. Once delivered, it is done.
        let unlogged = text.hasPrefix("/") && s.agent != .claude
        let send = Task.detached { SessionInput.send(s, text: full) }
        if !unlogged { sentAt = Date() }
        sending = send
        Task {
            let ok = await send.value
            if !ok, let i = pending.firstIndex(where: { $0.id == p.id }) { pending[i].failed = true }
            if ok, unlogged { pending.removeAll { $0.id == p.id } }
            notice = !ok ? String(localized: "보내지 못함 — 터미널 접근이 거부됨 (cmux는 재시작 후 가능)")
                : blockedByMenu ? String(localized: "에이전트가 선택을 기다리는 중이라 메시지가 메뉴 뒤에 대기함 — 위 선택지를 먼저 고를 것")
                : closesPanel ? String(localized: "터미널에 열려 있던 창을 닫고 보냄") : nil
        }
    }

    private func press(_ s: AgentSession, _ key: SessionInput.Key) {
        openScreen()  // keys answer menus; show what they act on
        Task.detached { _ = SessionInput.press(s, key) }
    }

    /// Opens the screen for a slash command or key; one the user opened with the toggle stays theirs.
    private func openScreen() {
        if !showScreen { showScreen = true; screenAuto = true }
    }

    private func poll(_ start: AgentSession) async {
        var lastPath = start.transcriptPath
        var round = 0
        while !Task.isCancelled {
            round += 1
            // Re-read the session every round: /clear starts a new conversation in the same process,
            // so the transcript path changes while the agent (pid) stays the same.
            let s = store.sessions.first { $0.id == sessionId } ?? start
            if s.transcriptPath != lastPath {
                lastPath = s.transcriptPath
                loaded = []; pending = []; live = nil; menu = nil
            }
            // Show the log at once on open; reading the terminal (0.1–0.2 s through cmux) follows.
            if loaded == nil, let path = s.transcriptPath {
                loaded = await Task.detached { TranscriptRenderer.items(path: path, agent: s.agent) }.value
            } else if loaded == nil {
                loaded = []  // a new session has no log file until its first message: nothing to load
            }
            let status = store.sessions.first { $0.id == sessionId }?.status
            let busy = status == .busy
            // A finished agent's screen only changes when someone types into it elsewhere; reading it
            // spawns a terminal CLI (cmux/tmux/Orca), so an idle conversation reads it every third round.
            let readScreen = status != .idle || menu != nil || round % 3 == 1
            let lastAgent = items.last { $0.role == .agent }?.text
            let kept = (screen, menu, live)
            let (newItems, newScreen, newMenu, newLive) = await Task.detached {
                () -> ([ChatItem], String?, TerminalMenu?, LiveReply?) in
                let items = s.transcriptPath.map { TranscriptRenderer.items(path: $0, agent: s.agent) } ?? []
                guard readScreen else { return (items, kept.0, kept.1, kept.2) }
                guard let pid = s.pid, case .text(let t, _) = TerminalSource.read(pid: pid, lines: 60) else {
                    return (items, nil, nil, nil)
                }
                let menu = TerminalMenu.parse(t)
                let lastLogged = items.last { $0.role == .agent }?.text ?? lastAgent
                var live = busy && menu == nil ? LiveReply.parse(t, alreadyLogged: lastLogged) : nil
                if busy && menu == nil {
                    live = live ?? LiveReply(text: "", status: nil)
                    live?.raw = LiveReply.turn(t)
                }
                let tail = t.split(separator: "\n", omittingEmptySubsequences: false).suffix(20).joined(separator: "\n")
                return (items, tail, menu, live)
            }.value
            if newItems != items {
                // Speak the newest agent reply once it is finished (in the log), not replies already there on open.
                let agentCount = newItems.filter { $0.role == .agent }.count
                if readReplies, let last = lastSpokenCount, agentCount > last,
                   let reply = newItems.last(where: { $0.role == .agent }) {
                    Speaker.shared.speak(reply.text, characterId: store.character(for: s)?.id)
                }
                lastSpokenCount = agentCount
                loaded = newItems
            } else if lastSpokenCount == nil {
                lastSpokenCount = newItems.filter { $0.role == .agent }.count
            }
            // A pending message is done once the log has it (as a prompt or a queued command).
            // Attached files may be logged differently (Claude Code turns an image path into "[Image #1]"),
            // so a message whose start matches counts too.
            let mine = newItems.filter { $0.role == .me }.suffix(30).map { $0.text.filter { !$0.isWhitespace } }
            let logged: (Pending) -> Bool = { p in
                guard !p.failed else { return false }
                let sent = p.sent.filter { !$0.isWhitespace }, typed = p.text.filter { !$0.isWhitespace }
                return mine.contains { $0 == sent || $0 == typed || (sent.count > 30 && $0.hasPrefix(sent.prefix(30))) }
            }
            // Write state only when it changes: every write redraws the whole window, several panes poll at once.
            if pending.contains(where: logged) { pending.removeAll(where: logged) }
            if newScreen != screen { screen = newScreen }
            let steady = readScreen ? steadyMenu(newMenu) : newMenu
            if steady != menu { menu = steady }
            if newLive != live { live = newLive }
            let panel = s.agent == .claude && (s.pid.map { ClaudeSource.panelOpen(pid: $0) } ?? false)
            if panel != panelOpen {
                panelOpen = panel
                if !panel {
                    focused = true  // back to typing here once the panel is closed
                    if screenAuto { showScreen = false; screenAuto = false }  // opened for the slash command
                }
            }
            // Fast while something is happening, so the reply appears as it is typed.
            try? await Task.sleep(for: .seconds(busy || newMenu != nil || panel ? 0.5 : 1.5))
        }
    }

    /// Model, context and rate limits change once per turn at most; a slow poll is enough.
    private func pollUsage() async {
        while !Task.isCancelled {
            if let s = session {
                let u = await Task.detached { UsageInfo.load(s) }.value
                if u != usage { usage = u }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}


/// Settings section: phone access through a Cloudflare quick tunnel, guarded by a pairing code.
struct MobileSettings: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject private var server = MobileServer.shared
    @ObservedObject private var tunnel = MobileTunnel.shared
    @AppStorage("mobileEnabled") private var enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("모바일 접속 (외부 인터넷)", isOn: $enabled)
                .onChange(of: enabled) { _, on in
                    if on { server.start(store: store); tunnel.start() } else { tunnel.stop(); server.stop() }
                }
            Text("폰 브라우저로 지도·대화·지시 보내기. Cloudflare 임시 주소로 열리며 앱을 다시 켜면 바뀜. 새 기기는 QR을 찍은 뒤 이 Mac에서 허용해야 연결됨.")
                .font(.caption).foregroundStyle(.secondary)
            if enabled {
                if let e = tunnel.error { Text(e).font(.caption).foregroundStyle(.orange) }
                HStack(alignment: .top, spacing: 14) {
                    // The QR holds the page address plus a one-time secret after '#', so it never reaches
                    // server logs; it is only shown for 60 s after pressing "연결 시작".
                    if let url = tunnel.url, let secret = server.pairingSecret, let qr = Self.qr(url + "/#pair=" + secret) {
                        VStack(spacing: 4) {
                            Image(nsImage: qr).interpolation(.none).resizable().frame(width: 140, height: 140)
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                Text("\(max(0, Int(server.secretExpires.timeIntervalSinceNow)))초 남음")
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 6).fill(.quaternary).frame(width: 140, height: 140)
                            .overlay(Image(systemName: "qrcode").font(.largeTitle).foregroundStyle(.secondary))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tunnel.url ?? String(localized: "주소 만드는 중…")).font(.caption.monospaced()).textSelection(.enabled)
                        HStack {
                            Button(server.pairingSecret == nil ? "연결 시작 (QR 60초 표시)" : "QR 숨기기") {
                                server.pairingSecret == nil ? server.beginPairing() : server.cancelPairing()
                            }
                            .disabled(tunnel.url == nil)
                            // PCs have no camera: the same one-time secret as a link, opening the desktop page (/desk).
                            if let url = tunnel.url, let secret = server.pairingSecret {
                                Button("PC용 링크 복사") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(url + "/desk#pair=" + secret, forType: .string)
                                }
                            }
                        }
                        Text("폰 카메라로 QR을 찍으면 이 Mac에 허용 창이 뜸 → 허용을 눌러야 연결됨. QR은 한 번만 쓸 수 있음.")
                            .font(.caption2).foregroundStyle(.secondary)
                        Text("PC(윈도우 수혁·브라우저)는 'PC용 링크 복사'로 받은 링크를 60초 안에 붙여넣기. 링크도 한 번만 쓸 수 있음.")
                            .font(.caption2).foregroundStyle(.secondary)
                        ForEach(server.devices) { d in
                            HStack(spacing: 6) {
                                Image(systemName: d.name == "iPhone" || d.name == "Android" ? "iphone" : "laptopcomputer")
                                Text("\(d.name) · 연결 \(d.issued.formatted(date: .abbreviated, time: .shortened)) · 마지막 \(d.lastUsed.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption2)
                                Button("끊기") { server.forget(d) }.controlSize(.mini)
                            }
                        }
                        Button("연결된 기기 모두 끊기") { server.forgetDevices() }.controlSize(.small)
                            .disabled(server.devices.isEmpty)
                    }
                }
            }
        }
    }

    static func qr(_ text: String) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}


/// Reports whether the end of the conversation is on screen. macOS 15+ reads the scroll position directly
/// (geometry preferences inside a ScrollView are not re-sent while scrolling there); macOS 14 falls back to
/// the end marker's position, measured as at the bottom until both values exist so nothing flashes on open.
private struct AtBottomTracker: ViewModifier {
    let changed: (Bool) -> Void
    @State private var endY: CGFloat = 0
    @State private var viewport: CGFloat = 0

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 40
            } action: { _, bottom in changed(bottom) }
        } else {
            content
                .onPreferenceChange(EndOffset.self) { endY = $0; report() }
                .onPreferenceChange(ViewportHeight.self) { viewport = $0; report() }
        }
    }

    private func report() { changed(viewport <= 0 || endY <= viewport + 40) }
}

private struct EndOffset: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct ViewportHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
