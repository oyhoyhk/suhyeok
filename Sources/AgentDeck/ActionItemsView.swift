import SwiftUI

/// Whether the action items card shows on dialogues (on by default) and whether it is folded to its title row.
enum ActionItemsPrefs {
    static let shownKey = "actionItemsShown"
    static let foldedKey = "actionItemsFolded"
    static let widthKey = "actionItemsWidth"
    /// Height of the list the user dragged to; 0 = as tall as the content, up to `autoCap`.
    static let heightKey = "actionItemsHeight"
    static let defaultWidth = 320.0
    static let autoCap = 300.0
}

/// Session header switch for the action items card.
struct ActionItemsToggle: View {
    @AppStorage(ActionItemsPrefs.shownKey) private var shown = true

    var body: some View {
        Toggle(isOn: $shown) { Label("할 일", systemImage: "checklist") }
            .toggleStyle(.button).controlSize(.small)
            .help("에이전트가 답변에서 남긴 할 일을 대화창 우측 상단에 띄우기")
    }
}

/// Card at the top right of a dialogue with the session's open action items; finished items and the history of
/// changes fold out below. Checking a box writes the agent's checklist file, so the agent sees it too.
/// Shows only when the checklist has items.
struct ActionItemsCard: View {
    let conversationId: String
    @AppStorage(ActionItemsPrefs.shownKey) private var shown = true
    @AppStorage(ActionItemsPrefs.foldedKey) private var folded = false
    @State private var items: [ActionItems.Item] = []
    @State private var events: [ActionItems.Event] = []
    @State private var showDone = false
    @State private var showHistory = false
    @State private var listHeight: CGFloat = 0
    @AppStorage(ActionItemsPrefs.widthKey) private var width = ActionItemsPrefs.defaultWidth
    @AppStorage(ActionItemsPrefs.heightKey) private var height = 0.0
    /// Size when the current drag began.
    @State private var dragStart: CGSize?

    private var listFrameHeight: CGFloat { height > 0 ? height : min(max(listHeight, 1), ActionItemsPrefs.autoCap) }

    private var open: [ActionItems.Item] { items.filter { !$0.done } }
    /// The history is read only while it is shown or orders the finished items.
    private var needsHistory: Bool { showHistory || showDone }
    private var done: [ActionItems.Item] { ActionItems.recentlyDone(items, history: events) }

    var body: some View {
        VStack { if shown && !items.isEmpty { card } }
            .task(id: "\(conversationId)|\(shown)|\(needsHistory)") {
                guard shown else { return }
                while !Task.isCancelled {
                    await load()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
    }

    private func load() async {
        let id = conversationId, withHistory = needsHistory
        let (i, e) = await Task.detached { (ActionItems.read(id), withHistory ? ActionItems.history(id) : nil) }.value
        // Write state only when it changes: every write redraws the window.
        if i != items { items = i }
        if let e, e != events { events = e }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checklist")
                Text(open.isEmpty ? "할 일 모두 끝남" : "할 일 \(open.count)").font(.callout.bold())
                Spacer()
                Button { folded.toggle() } label: { Image(systemName: folded ? "chevron.down" : "chevron.up") }
                    .help(folded ? "펼치기" : "접기")
                Button { shown = false } label: { Image(systemName: "xmark") }
                    .help("숨기기 — 세션 위 '할 일' 버튼으로 다시 띄움")
            }
            .buttonStyle(.borderless)
            if !folded {
                // As tall as its content (scrolling past the cap) until the user drags a height.
                ScrollView {
                    list.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: listFrameHeight)
            }
        }
        .padding(10)
        .frame(width: width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.15)))
        // The card hangs from the top right, so its left and bottom edges are the ones to drag.
        .overlay(alignment: .leading) { edge(width: true, height: false).frame(width: 6) }
        .overlay(alignment: .bottom) { if !folded { edge(width: false, height: true).frame(height: 6) } }
        .overlay(alignment: .bottomLeading) { if !folded { corner } }
        .shadow(radius: 6, y: 2)
    }

    private func edge(width w: Bool, height h: Bool) -> some View {
        Color.clear.contentShape(Rectangle())
            .onHover { inside in
                if inside { (w ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
            }
            .gesture(resize(width: w, height: h))
    }

    private var corner: some View {
        Image(systemName: "arrow.down.left").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
            .frame(width: 14, height: 14).contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.crosshair.push() } else { NSCursor.pop() } }
            .gesture(resize(width: true, height: true))
            .onTapGesture(count: 2) { width = ActionItemsPrefs.defaultWidth; height = 0 }
            .help("드래그로 크기 조절 · 두 번 누르면 원래 크기")
    }

    /// Global coordinates: the dragged edge moves with the card, so local ones would shift under the pointer.
    private func resize(width w: Bool, height h: Bool) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { g in
                let from = dragStart ?? CGSize(width: width, height: listFrameHeight)
                dragStart = from
                if w { width = min(max(from.width - g.translation.width, 240), 720) }
                if h { height = min(max(from.height + g.translation.height, 60), 800) }
            }
            .onEnded { _ in dragStart = nil }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(open.enumerated()), id: \.offset) { row($0.element) }
            if !done.isEmpty {
                DisclosureGroup("끝남 \(done.count)", isExpanded: $showDone) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(done.enumerated()), id: \.offset) { row($0.element) }
                    }.padding(.top, 4)
                }
                .font(.caption)
            }
            DisclosureGroup("이력", isExpanded: $showHistory) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(events.reversed().enumerated()), id: \.offset) { history($0.element) }
                }.padding(.top, 4)
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ item: ActionItems.Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { toggle(item) } label: { Image(systemName: item.done ? "checkmark.square.fill" : "square") }
                .buttonStyle(.borderless)
            Text(item.text).font(.callout).strikethrough(item.done).foregroundStyle(item.done ? .secondary : .primary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func history(_ e: ActionItems.Event) -> some View {
        let (label, color): (String, Color) = switch e.kind {
        case .added: ("추가", .blue)
        case .done: ("완료", .green)
        case .reopened: ("다시 열림", .orange)
        case .removed: ("삭제", .red)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(e.at, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            Text(label).font(.caption2.bold()).foregroundStyle(color)
            Text(e.text).font(.caption2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggle(_ item: ActionItems.Item) {
        let id = conversationId
        Task {
            await Task.detached { ActionItems.toggle(id, text: item.text) }.value
            await load()
        }
    }
}
