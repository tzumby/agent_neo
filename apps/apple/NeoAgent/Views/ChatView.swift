import AgentAPI
import ChatCore
import DesktopViewer
import SwiftUI

/// One conversation's chat. The home around it keeps the store in sync
/// (DesktopSync) and decides which conversation shows.
struct ChatView: View {
    let store: ChatStore
    let conversation: Conversation
    let client: AgentClient
    let desktopName: String
    let endpoint: DesktopEndpoint?
    let connectionKey: String

    @State private var showingSettings = false
    @State private var showingMemory = false
    @State private var showingUsage = false
    /// Stop was pressed with messages queued: it drops them, so it asks first.
    @State private var confirmingStop = false
    @State private var renaming: AgentSession?
    @State private var deleting: AgentSession?
    #if os(iOS)
        @State private var takeOver: TakeOverRequest?
        @Environment(\.dismiss) private var dismiss
    #else
        @Environment(\.openWindow) private var openWindow
        @Environment(DesktopSession.self) private var session
    #endif
    @State private var position = ScrollPosition(edge: .bottom)
    /// The spinner above the oldest message loaded is on screen.
    @State private var olderInView = false
    /// The oldest event of the chat on screen, to spot an older page going in (`keepPlace`).
    @State private var oldestShown: Int?
    #if os(macOS)
        /// Scrolled to the end: what the agent adds keeps it there (`followEnd`).
        @State private var atEnd = true
        /// How far the chat's content starts below the window's top (the
        /// toolbar and the banners): the height of the white the title sits on.
        @State private var topInset: CGFloat = 0
    #endif
    @State private var sent = 0
    /// A key in the message about to be sent: offer to save it instead.
    @State private var foundKey: KeyDetector.Found?
    @State private var savingKey: SecretEditor.Target?
    @FocusState private var composing: Bool
    @Environment(PushCenter.self) private var push
    @Environment(\.openConversation) private var openConversation

    var body: some View {
        presentations(over: chat)
            .sensoryFeedback(.impact(weight: .light), trigger: sent)
            .environment(\.chatStore, store)
            .environment(\.agentClient, client)
            .environment(\.takeOver, endpoint == nil ? nil : TakeOverAction { openDesktop(for: $0.id) })
            .environment(\.openTask, OpenTask { task in showTask(task) })
            // Under the splash until the first chat is in (the Mac's toolbar isn't covered by it).
            .toolbarVisibility(store.ready ? .automatic : .hidden, for: .appBar)
            // Its newest page; again with a new Tailscale session's client.
            .task(id: "\(conversation.id)|\(connectionKey)") { await store.open(conversation.id, client: client) }
            // A new Tailscale session restarts the search with its client.
            .task(id: "\(push.pendingCardID ?? "")|\(push.pendingSession ?? "")|\(store.selected)|\(connectionKey)") {
                await openNotificationCard()
            }
    }

    /// A notification was tapped: show its card. The home opens its
    /// conversation first. After the app was suspended the chat catches up
    /// first (`ChatStore.locate`), so a card that's still on its way isn't
    /// reported gone.
    private func openNotificationCard() async {
        guard let id = push.pendingCardID, push.pendingSession == nil, conversation.id == store.selected,
            !push.loggingOut
        else { return }
        let dismissingSheet = showingSettings || showingMemory || showingUsage
        showingSettings = false
        showingMemory = false
        showingUsage = false
        if dismissingSheet { try? await Task.sleep(for: .milliseconds(450)) }
        let found = await store.locate(id, in: conversation.id, client: client)
        guard !Task.isCancelled, push.pendingCardID == id else { return }
        switch found {
        case .waiting:
            withAnimation(.snappy) { position.scrollTo(id: id, anchor: .center) }
        case .settled:
            store.notice = "That request was already answered, or it expired."
        case .missing:
            store.notice = "That request isn't in the chat any more."
        case .unreachable:
            break  // the chat stays open at its end, where the card shows once the desktop answers
        }
        push.pendingCardID = nil
    }

    /// The conversation with its bars: the banners, the composer.
    private var chat: some View {
        messages
            .scrollDismissesKeyboard(.interactively)
            #if os(macOS)
                // Under the banners (they're added after): the white the title sits on.
                .overlay(alignment: .top) { TitleScrim(height: topInset) }
            #endif
            .overlay {
                if empty {
                    EmptyChat(desktopName: desktopName)
                } else if store.ready, !conversation.loaded {
                    // Another conversation, opened: its newest page is on its way.
                    ProgressView()
                }
            }
            .bar(.top) {
                if store.ready {
                    VStack(spacing: 8) {
                        if store.status?.budget?.paused == true {
                            BudgetBanner { showingUsage = true }
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        if let banner = StageBanner.for(store.status, here: conversation.id, title: title(of:)) {
                            StageBanner(banner: banner) { follow(banner) }
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .frame(maxWidth: Theme.column)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                }
            }
            .animation(.snappy, value: store.status?.stage)
            .animation(.snappy, value: store.status?.budget?.paused)
            .bar(.bottom) { bottomBar }
            .animation(.snappy, value: store.status?.needsModelKey)
            .background(Theme.background)
            .inlineTitle()
            .toolbar { toolbar }
            #if os(macOS)
                // The conversation's title (alone, the desktop's): the window's,
                // and in the toolbar as an item of its own (MacTitle), with room
                // from the sidebar's edge.
                .navigationTitle(conversations ? title : desktopName)
                // The toolbar over the chat is the chat's white, not the window's
                // grey (its own background would cover the sidebar's grey too): no
                // background, and TitleScrim under it.
                .toolbarBackground(.hidden, for: .windowToolbar)
            #endif
            .confirmationDialog(
                "Stop the task?", isPresented: $confirmingStop, titleVisibility: .visible
            ) {
                Button(conversation.queue.count == 1 ? "Stop and drop it" : "Stop and drop them", role: .destructive) {
                    stopNow()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                let count = conversation.queue.count
                Text(
                    count == 1
                        ? "Stopping also drops the message queued after it."
                        : "Stopping also drops the \(count) messages queued after it.")
            }
    }

    /// The composer, or (archived) the way back.
    private var bottomBar: some View {
        VStack(spacing: 10) {
            if archived {
                ArchivedBar {
                    Task { await store.setArchived(false, conversation.id, client: client) }
                }
            } else {
                if let needed = store.status?.needsModelKey {
                    // No key for the chat model's provider: asked for here,
                    // so a new desktop's first message can go.
                    ModelKeyBanner(provider: needed, store: store, client: client)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if empty {
                    Suggestions { send($0) }
                }
                Composer(
                    text: Bindable(conversation).draft, busy: conversation.busy, stopping: conversation.stopping,
                    canSend: store.connection == .live, queues: conversations, focus: $composing,
                    agentName: agentName, photos: conversation.photos, photosHeld: photosHeld,
                    canAttach: canAttach, onAttach: attach,
                    onRemovePhoto: { store.detach($0, from: conversation.id) },
                    onSend: { send(conversation.draft) }, onStop: stop
                ) {
                    HStack(spacing: 2) {
                        // Photos (agentd 0.31.0, docs/photos.md).
                        if store.status?.takesPhotos == true {
                            PhotoAttachButton(enabled: canAttach, help: attachHelp, onPick: attach)
                        }
                        DesktopMenu(store: store, client: client, desktopName: desktopName)
                    }
                } trailing: {
                    ModelPicker(store: store, client: client)
                }
            }
        }
        .frame(maxWidth: Theme.column)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    /// Settings, Memory, Usage, the key dialog and editor, and (on the
    /// iPhone) the take-over view, over the chat. The store's notices show
    /// from the home (DesktopSync).
    private func presentations(over content: some View) -> some View {
        content
            .sheet(isPresented: $showingSettings) {
                NavigationStack { SettingsView(store: store, client: client) }
                    .macSheetSize()
            }
            .sheet(isPresented: $showingMemory) {
                NavigationStack {
                    MemoryView(client: client)
                        .toolbar { Button("Done") { showingMemory = false } }
                }
                .macSheetSize(width: 560, height: 640)
            }
            .sheet(isPresented: $showingUsage) {
                NavigationStack {
                    UsageView(store: store, client: client)
                        .toolbar { Button("Done") { showingUsage = false } }
                }
                .macSheetSize(width: 560, height: 700)
            }
            #if os(iOS)
                .fullScreenCover(item: $takeOver) { request in
                    Group {
                        if let endpoint {
                            TakeOverView(endpoint: endpoint, actionID: request.actionID, store: store, client: client)
                        } else {
                            // Tailscale is restarting (e.g. the app was in the background).
                            VStack(spacing: 16) {
                                ProgressView("Reconnecting to Tailscale…")
                                Button("Close") { takeOver = nil }.secondaryButton()
                            }
                        }
                    }
                    // The desktop viewer stays dark, whatever the chat's appearance.
                    .preferredColorScheme(.dark)
                }
            #else
                // ⌘, opens Settings while this window is in front.
                .focusedSceneValue(\.openSettings, OpenSettings { showingSettings = true })
            #endif
            .confirmationDialog(
                "This looks like a \(foundKey?.label ?? "key")",
                isPresented: Binding(get: { foundKey != nil }, set: { if !$0 { foundKey = nil } }),
                titleVisibility: .visible, presenting: foundKey
            ) { found in
                Button("Save it on your desktop") { savingKey = .new(found) }
                Button("Send it in the chat anyway", role: .destructive) { send(conversation.draft, checked: true) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Messages go to the AI model and stay in the chat. A key saved on your desktop is given to commands by name, and the agent never sees it.")
            }
            .sheet(item: $savingKey) { target in
                NavigationStack {
                    SecretEditor(client: client, target: target) { name in
                        // The message keeps its meaning, without the key.
                        if case .new(let found?) = target {
                            conversation.draft = conversation.draft.replacingOccurrences(of: found.value, with: "$\(name)")
                        }
                    }
                }
                .macSheetSize(height: 420)
            }
            .conversationEditing(store: store, client: client, renaming: $renaming, deleting: $deleting)
    }

    /// The conversation, newest at the bottom, its queued messages under it;
    /// older pages load as the user scrolls up to the oldest one loaded. A
    /// VStack, not a lazy one: only the pages loaded are in it, and its exact
    /// height keeps the place when a page goes in above (a lazy stack only
    /// estimates rows not yet shown).
    private var messages: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if conversation.hasOlder {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .onScrollVisibilityChange(threshold: 0.01) { olderInView = $0 }
                        .task(id: OlderPage(inView: olderInView, oldest: conversation.oldestLoaded)) {
                            while olderInView, !Task.isCancelled, conversation.hasOlder,
                                await !store.loadOlder(conversation, client: client)
                            {
                                try? await Task.sleep(for: .seconds(3))  // offline: try again while in view
                            }
                        }
                }
                ForEach(conversation.timeline.visibleItems) { item in
                    ChatRow(item: item).equatable()
                }
                if conversation.busy {
                    WorkingIndicator(
                        since: conversation.stopping ? nil : conversation.timeline.workingSince,
                        waitingFor: conversation.stopping ? nil : conversation.waitingFor?.name)
                }
                let queue = conversation.queue
                ForEach(Array(queue.enumerated()), id: \.element.id) { index, message in
                    QueuedBubble(message: message, position: queue.count > 1 ? index + 1 : nil) {
                        Task { await store.remove(message, from: conversation.id, client: client) }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                }
            }
            .animation(.snappy(duration: 0.25), value: conversation.queue.map(\.id))
            .scrollTargetLayout()
            // A VStack is only as wide as its rows: without any (an empty
            // chat), the scroll view and the empty state over it shrank.
            .frame(maxWidth: Theme.column, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .scrollPosition($position)
        // Start at the newest message and stay there as the agent adds more.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { old, new in
            #if os(macOS)
                let olderPage = conversation.oldestLoaded != oldestShown
            #endif
            keepPlace(old, new)
            #if os(macOS)
                followEnd(old, new, olderPage: olderPage)
                if new.contentInsets.top != topInset { topInset = new.contentInsets.top }
            #endif
        }
        #if os(macOS)
            // The Mac's scroll view starts at the top when the first page comes
            // after it appeared (empty): go to the end, under the splash.
            .onChange(of: conversation.loaded) { _, loaded in
                if loaded { position.scrollTo(edge: .bottom) }
            }
        #endif
    }

    /// An older page went in above. Scrolled up to the top, the scroll view
    /// keeps its offset, which would show the new page's first messages (and
    /// its spinner, loading the next page, and the next): move down by the
    /// height that went in, so what was on screen stays put. (Runs as the
    /// content's size changes, which comes before an onChange of the store.)
    private func keepPlace(_ old: ScrollGeometry, _ new: ScrollGeometry) {
        let oldest = conversation.oldestLoaded
        guard oldest != oldestShown else { return }
        defer { oldestShown = oldest }
        let added = new.contentSize.height - old.contentSize.height
        guard let shown = oldestShown, let oldest, oldest < shown, added > 0,
            // Not moved down by the scroll view itself (scrolled to the end, it
            // keeps the end); a finger still dragging moves only a little.
            new.contentOffset.y - old.contentOffset.y < added / 2
        else { return }
        // scrollTo(y:) counts from the content's top; contentOffset includes the top inset (the bars).
        position.scrollTo(y: new.contentOffset.y + added + new.contentInsets.top)
    }

    #if os(macOS)
        /// The Mac's scroll view doesn't keep its end as the content grows
        /// (`defaultScrollAnchor(.bottom, for: .sizeChanges)` does nothing
        /// there), so new messages went in below the window. Scrolled to the
        /// end, it goes back there; scrolled up to read, it stays put. Only
        /// scrolling decides which: the content's height unchanged and the
        /// offset moved (other updates come between growing and catching up).
        private func followEnd(_ old: ScrollGeometry, _ new: ScrollGeometry, olderPage: Bool) {
            if new.contentSize.height != old.contentSize.height {
                if atEnd, !olderPage { position.scrollTo(edge: .bottom) }
            } else if new.contentOffset.y != old.contentOffset.y {
                // Within a few lines of the end (the composer covers the last ones).
                atEnd = new.visibleRect.maxY >= new.contentSize.height - 80
            }
        }
    #endif

    /// Closes Settings and scrolls to a task's conversation (the message that
    /// started it), loading older chat until it's there. A task of another
    /// conversation (one that's loaded) opens that one.
    private func showTask(_ task: String) {
        showingSettings = false
        showingMemory = false
        Task {
            try? await Task.sleep(for: .milliseconds(450))  // the sheet closing
            var target = prompt(of: task)
            if target == nil, let other = store.conversation(startingTask: task), let openConversation {
                openConversation.open(other)
                return
            }
            while target == nil, await store.loadOlder(conversation, client: client) {
                target = prompt(of: task)
            }
            if let target {
                withAnimation(.snappy) { position.scrollTo(id: target, anchor: .top) }
            } else {
                store.notice = "Couldn't find that conversation in the chat."
            }
        }
    }

    /// The id of the row where a task started: its message, or its report.
    private func prompt(of task: String) -> String? {
        conversation.timeline.itemID(startingTask: task)
    }

    /// Where the stage banner leads. A banner about another conversation
    /// opens it (and its card, the way a notification does).
    private func follow(_ banner: StageBanner.Banner) {
        if let elsewhere = banner.elsewhere {
            if case .item(let id) = banner.target { push.pendingCardID = id }
            push.pendingSession = elsewhere.id
            return
        }
        switch banner.target {
        case .item(let id):
            withAnimation(.snappy) { position.scrollTo(id: id, anchor: .center) }
        case .task(let task):
            showTask(task)
        case .lastAction:
            let action = conversation.timeline.items.last { if case .action = $0 { true } else { false } }
            if let action { withAnimation(.snappy) { position.scrollTo(id: action.id, anchor: .center) } }
        case .memory:
            showingMemory = true
        case .none:
            break
        }
    }

    /// The desktop has conversations: the list is shown, and sending while
    /// it works queues.
    private var conversations: Bool { store.conversationsAvailable == true }

    /// What agentd last said about this conversation.
    private var listing: AgentSession? { store.session(conversation.id) }

    /// An agent the user made goes by its name (docs/project-agents.md); nil
    /// for the main agent.
    private var agentName: String? {
        store.agent == AgentInfo.main ? nil : store.currentAgent?.name
    }

    /// The conversation's title: an agent's own conversation, the agent's
    /// name (renamed since, too).
    private var title: String {
        if let agent = store.currentAgent, !agent.isMain, agent.homeSession == conversation.id { return agent.name }
        return listing?.displayTitle ?? "Conversation"
    }

    private func title(of id: String) -> String? { store.session(id)?.displayTitle }

    /// Archived: it can be read, and brought back to write in it.
    private var archived: Bool { listing?.archived == true }

    /// Nothing said yet in this conversation.
    private var empty: Bool {
        conversation.loaded && conversation.timeline.items.isEmpty && conversation.queue.isEmpty
            && store.connection == .live
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // With conversations, Settings is on the iPhone's list (the back
        // button is here) and at the foot of the Mac's sidebar.
        if !conversations {
            ToolbarItemGroup(placement: .barLeading) { settingsButton }
        }
        #if os(iOS)
            ToolbarItem(placement: .principal) {
                ConversationTitle(
                    title: conversations ? title : desktopName, rename: renameAction, archive: archiveAction)
            }
        #else
            // Room between the sidebar's edge and the title, as in ChatGPT.
            ToolbarItem(placement: .navigation) {
                Color.clear.frame(width: 6, height: 1).accessibilityHidden(true)
            }
        #endif
        ToolbarItemGroup(placement: .barTrailing) {
            Button("Your desktop", systemImage: "display") { openDesktop(for: nil) }
                .disabled(endpoint == nil)
            #if os(iOS)
                if conversations, let openConversation {
                    Button("New conversation", systemImage: "square.and.pencil") { openConversation.new() }
                }
            #endif
        }
    }

    /// The title menu renames or archives a listed conversation.
    private var renameAction: (() -> Void)? {
        guard conversations, !archived, let listing else { return nil }
        return { renaming = listing }
    }

    private var archiveAction: (() -> Void)? {
        guard conversations, !archived, listing != nil else { return nil }
        return archive
    }

    private var settingsButton: some View {
        Button("Settings", systemImage: "slider.horizontal.3") { showingSettings = true }
    }

    /// Archives it from its title menu, and goes back to the list.
    private func archive() {
        let id = conversation.id
        Task {
            await store.setArchived(true, id, client: client)
            #if os(iOS)
                if store.session(id)?.archived == true { dismiss() }
            #endif
        }
    }

    /// Opens the take-over view, for an Action needed card or just to look:
    /// full screen on the iPhone, its own window on the Mac.
    private func openDesktop(for actionID: String?) {
        // Each agent has its own Chrome, and another's may be in front: this
        // conversation's comes forward, at the card's tab (an older desktop answers 404).
        let id = conversation.id
        Task { try? await client.sessionBrowserFront(id, action: actionID) }
        #if os(iOS)
            takeOver = TakeOverRequest(actionID: actionID)
        #else
            session.takeOverAction = actionID
            openWindow(id: DesktopSession.desktopWindow)
        #endif
    }

    /// Stop drops the queued messages too: with some, it asks first.
    private func stop() {
        if conversation.queue.isEmpty { stopNow() } else { confirmingStop = true }
    }

    private func stopNow() {
        let id = conversation.id
        Task { await store.stop(id, client: client) }
    }

    /// The chat model, in words, for what the paperclip says.
    private var modelLabel: String {
        store.status.map { ModelName.display($0.settings.model) } ?? "This model"
    }

    /// The paperclip works: a model that sees photos, a desktop it can reach, room for more.
    private var canAttach: Bool {
        store.status?.seesPhotos == true && store.connection == .live
            && conversation.photos.count < Photos.perMessage
    }

    private var attachHelp: String {
        store.status?.seesPhotos == true ? "Attach photos" : "\(modelLabel) can't see photos: pick another model to attach one"
    }

    /// Photos wait in the composer for a model that can see them.
    private var photosHeld: String? {
        conversation.photos.isEmpty || store.status?.seesPhotos == true
            ? nil : "\(modelLabel) can't see photos. Pick a model that can, or remove them."
    }

    private func attach(_ images: [Data]) {
        guard !images.isEmpty else { return }
        let id = conversation.id
        Task { await store.attach(images, to: id, client: client) }
    }

    /// `checked`: the user chose to send a message with a key in it.
    private func send(_ text: String, checked: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let photos = conversation.photos
        guard !text.isEmpty || !photos.isEmpty else { return }
        // Still uploading, or for a model that can't see them: Send is off.
        guard !conversation.preparingPhotos, photosHeld == nil else { return }
        if !checked, let found = KeyDetector.find(in: text) {
            foundKey = found
            return
        }
        conversation.draft = ""
        conversation.photos = []
        sent += 1
        #if os(macOS)
            // At once: offsets seen mid-animation would read as scrolled up.
            atEnd = true
            position.scrollTo(edge: .bottom)
        #else
            withAnimation(.snappy) { position.scrollTo(edge: .bottom) }
        #endif
        let id = conversation.id
        let chat = conversation
        Task {
            let went = await store.send(text, images: photos.compactMap(\.uploaded), to: id, client: client)
            // Didn't go: the photos are back in the composer, to try again.
            if !went, chat.photos.isEmpty { chat.photos = photos }
        }
    }
}

/// When to (re)load the page before the oldest one: the spinner came into
/// view, or a page came and it's still in view.
private struct OlderPage: Equatable {
    let inView: Bool
    let oldest: Int?
}

// MARK: - Composer

/// The floating input, as ChatGPT's: a white card that grows to eight lines,
/// with a row under the text for the desktop (left), the model and Send
/// (right). Send turns into Stop while the agent works; on a desktop with
/// conversations, typing while it works brings Send back beside Stop, and
/// sending then queues the message.
private struct Composer<Leading: View, Trailing: View>: View {
    @Binding var text: String
    let busy: Bool
    let stopping: Bool
    let canSend: Bool
    /// Sending while it works queues the message (an older desktop refuses it).
    let queues: Bool
    var focus: FocusState<Bool>.Binding
    /// The agent the user made that this chat is with (nil: the main agent).
    let agentName: String?
    /// Photos to go with the message (docs/photos.md), and why they wait, if they do.
    let photos: [DraftPhoto]
    let photosHeld: String?
    /// Pasting or dropping a photo works (the Mac).
    let canAttach: Bool
    let onAttach: ([Data]) -> Void
    let onRemovePhoto: (DraftPhoto.ID) -> Void
    let onSend: () -> Void
    let onStop: () -> Void
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && photos.isEmpty }

    /// Photos still uploading, or for a model that can't see them.
    private var photosWait: Bool { photos.contains { !$0.ready } || photosHeld != nil }

    /// Send shows when idle, and while it works once there's something to queue.
    private var showsSend: Bool { !busy || (queues && !empty) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !photos.isEmpty {
                DraftPhotoTray(photos: photos, held: photosHeld, onRemove: onRemovePhoto)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
            }
            TextField(busy && queues ? "Queue a message" : agentName.map { "Ask \($0)" } ?? "Ask your desktop", text: $text, axis: .vertical)
                .lineLimit(1...8)
                .focused(focus)
                .textFieldStyle(.plain)
                #if os(macOS)
                    // Return sends, as in Messages (⌥Return starts a new line).
                    .onSubmit { if showsSend, canSend, !photosWait { onSend() } }
                #endif
                .padding(.horizontal, 18)
                .padding(.top, photos.isEmpty ? 15 : 4)
            // Never wider than the composer: on an iPhone a long desktop or
            // model name (or a large text size) would otherwise widen the
            // whole chat past the screen's edges. The desktop's name gives
            // way first, then the model's.
            HStack(spacing: 10) {
                leading
                Spacer(minLength: 8)
                trailing.layoutPriority(1)
                buttons.layoutPriority(2)
            }
            .padding(.leading, 12)
            .padding(.trailing, 9)
            .padding(.bottom, 9)
        }
        .contentShape(.rect)
        // A tap anywhere on it (not a control) goes to the text.
        .onTapGesture { focus.wrappedValue = true }
        .takesPhotos(enabled: canAttach, onAttach)
        .floating(.rect(cornerRadius: 26))
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            if busy && stopping {
                // Pressed: feedback at once, until the task has ended.
                ProgressView()
                    .controlSize(.small)
                    .tint(showsSend ? Color.primary : Theme.onProminent)
                    .frame(width: 34, height: 34)
                    .background(showsSend ? Theme.chip : Theme.prominent, in: .circle)
                    .accessibilityLabel("Stopping")
                    .transition(.scale.combined(with: .opacity))
            } else if busy {
                // Beside Send, Stop steps back to a grey circle.
                Button(action: onStop) {
                    Image(systemName: "stop.fill").font(.system(size: 12, weight: .bold))
                }
                .buttonStyle(SendButtonStyle(prominent: !showsSend))
                .accessibilityLabel("Stop")
                .help("Stop")
                .transition(.scale.combined(with: .opacity))
            }
            if showsSend {
                Button(action: onSend) {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold))
                }
                .buttonStyle(SendButtonStyle())
                .accessibilityLabel(busy ? "Queue" : "Send")
                .help(busy ? "Queue" : "Send")
                .disabled(empty || !canSend || photosWait)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: busy)
        .animation(.snappy(duration: 0.2), value: stopping)
        .animation(.snappy(duration: 0.2), value: showsSend)
    }
}

/// A near-black circle with a white glyph (or, not prominent, a grey one),
/// faded when disabled; shrinks on press.
private struct SendButtonStyle: ButtonStyle {
    var prominent = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(prominent ? Theme.onProminent : Color.primary)
            .frame(width: 34, height: 34)
            .background(prominent ? Theme.prominent.opacity(isEnabled ? 1 : 0.2) : Theme.chip, in: .circle)
            .contentShape(.circle)
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// The composer's left: the desktop, with a dot for the connection; its menu
/// says how it's connected and turns browser actions on or off.
private struct DesktopMenu: View {
    let store: ChatStore
    let client: AgentClient
    let desktopName: String

    var body: some View {
        Menu {
            Section(desktopName) {
                Text(connectionText)
            }
            if let status = store.status {
                Toggle("Browser actions", isOn: actionsBinding(status))
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                Text(desktopName).lineLimit(1)
            }
            .font(.app(.subheadline))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .composerLabelSize()
        .accessibilityLabel("\(desktopName): \(connectionText)")
        .help("\(desktopName): \(connectionText)")
    }

    private var dotColor: Color {
        switch store.connection {
        case .live: .green
        case .connecting: .gray
        case .offline: .orange
        }
    }

    private var connectionText: String {
        switch store.connection {
        case .live: "Connected"
        case .connecting: "Connecting…"
        case .offline(let reason): "Offline: \(reason)"
        }
    }

    private func actionsBinding(_ status: AgentStatus) -> Binding<Bool> {
        Binding(
            get: { status.settings.allowActions },
            set: { allow in
                Task {
                    if let problem = await store.updateSettings(allowActions: allow, client: client) {
                        store.notice = problem
                    }
                }
            })
    }
}

/// The composer's right, beside Send: the model, with a menu to switch it.
private struct ModelPicker: View {
    let store: ChatStore
    let client: AgentClient

    var body: some View {
        if let status = store.status {
            Menu {
                Picker("Model", selection: modelBinding(status)) {
                    ForEach(status.knownModels, id: \.self) { Text(ModelName.display($0)).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) {
                    Text(ModelName.display(status.settings.model)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
                .font(.app(.subheadline))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .composerLabelSize()
            .accessibilityLabel("Model: \(ModelName.display(status.settings.model))")
            .help("Model")
        }
    }

    private func modelBinding(_ status: AgentStatus) -> Binding<String> {
        Binding(
            get: { status.settings.model },
            set: { model in
                Task {
                    if let problem = await store.updateSettings(model: model, client: client) { store.notice = problem }
                }
            })
    }
}

extension View {
    /// A composer menu's size: its label's own on the Mac, whose window has
    /// room; on an iPhone it may shrink (its name truncates) so the row fits.
    fileprivate func composerLabelSize() -> some View {
        #if os(macOS)
            fixedSize()
        #else
            fixedSize(horizontal: false, vertical: true)
        #endif
    }
}

// MARK: - Queued messages

/// A message waiting its turn: grey and dashed, under the chat, with its
/// place in line when there's more than one, and a ✕ to take it back.
private struct QueuedBubble: View {
    let message: QueuedMessage
    /// 1 is next; nil when it's the only one.
    let position: Int?
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "clock")
                Text(position.map { "Queued · \($0)" } ?? "Queued")
            }
            .font(.app(.caption).weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.trailing, 6)
            if !message.images.isEmpty {
                SentPhotos(ids: message.images).opacity(0.6)
            }
            HStack(alignment: .top, spacing: 10) {
                Text(message.text.isEmpty ? (message.images.count == 1 ? "A photo" : "\(message.images.count) photos") : message.text)
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Theme.chip, in: .circle)
                        .contentShape(.circle.inset(by: -8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove from the queue")
                .help("Remove from the queue")
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .padding(.vertical, 12)
            .background(Theme.inset, in: .rect(cornerRadius: 24))
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 56)
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { Clipboard.copy(message.text) }
            Button("Remove from the queue", systemImage: "xmark", role: .destructive, action: remove)
        }
    }
}

// MARK: - Banners and bars

/// This month's budget is used up: new messages wait. Leads to Usage.
private struct BudgetBanner: View {
    let openUsage: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.100percent")
                .font(.app(.title3))
                .foregroundStyle(Theme.amber)
            // Wraps at the width it gets. Not fixedSize: the Mac's split view
            // measures the chat's minimum height at a sliver of width, where
            // the text would stand a thousand points tall and push the
            // composer out of the window.
            Text("This month's budget is used up. New messages wait until you raise it.")
                .font(.app(.subheadline).weight(.medium))
                .lineLimit(1...4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Usage", action: openUsage)
                .font(.app(.subheadline).weight(.semibold))
                .secondaryButton()
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .floating(.rect(cornerRadius: 22))
        .accessibilityElement(children: .contain)
    }
}

/// In place of the composer while the conversation is archived.
private struct ArchivedBar: View {
    let unarchive: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Label("Archived", systemImage: "archivebox")
                .font(.app(.subheadline).weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Unarchive", action: unarchive)
                .font(.app(.subheadline).weight(.semibold))
                .secondaryButton()
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .floating(.capsule)
    }
}

// MARK: - Title

#if os(macOS)
    /// What the title sits on: the chat's white behind the toolbar (which has
    /// no background of its own) and the banners, fading to clear below them,
    /// so messages scrolled up go under it rather than through the title.
    /// `height`: where the chat's content starts (its scroll view's top inset).
    private struct TitleScrim: View {
        let height: CGFloat

        var body: some View {
            VStack(spacing: 0) {
                Theme.background.frame(height: height)
                LinearGradient(
                    colors: [Theme.background, Theme.background.opacity(0)], startPoint: .top, endPoint: .bottom
                )
                .frame(height: 28)
            }
            // From the window's top, wherever the chat's frame starts.
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
#endif

#if os(iOS)
    /// The iPhone's bar: the conversation's title (alone, the desktop's), with
    /// a menu to rename or archive it.
    private struct ConversationTitle: View {
        let title: String
        var rename: (() -> Void)?
        var archive: (() -> Void)?

        var body: some View {
            if rename == nil && archive == nil {
                label(chevron: false)
            } else {
                Menu {
                    if let rename { Button("Rename…", systemImage: "pencil", action: rename) }
                    if let archive { Button("Archive", systemImage: "archivebox", action: archive) }
                } label: {
                    label(chevron: true)
                        .padding(.horizontal, 4)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title), conversation menu")
            }
        }

        private func label(chevron: Bool) -> some View {
            HStack(spacing: 5) {
                Text(title)
                    .font(.app(.headline))
                    .lineLimit(1)
                if chevron {
                    Image(systemName: "chevron.down")
                        .font(.app(.caption2).weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 200)
        }
    }
#endif

// MARK: - Working

/// Three dots that pulse while the agent works, and how long it has been at
/// it ("Working · 24 min", from a minute on): all the chat shows of it. While
/// it waits on one of the user's agents: "Waiting for Research".
private struct WorkingIndicator: View {
    /// When the running task started (nil while stopping, or unknown).
    let since: Date?
    /// The agent it waits on (tell_agent's `wait`), by name.
    var waitingFor: String?

    private var doing: String { waitingFor.map { "Waiting for \($0)" } ?? "Working" }

    var body: some View {
        TimelineView(.animation) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { dot in
                        Circle()
                            .frame(width: 7, height: 7)
                            .opacity(0.25 + 0.6 * pulse(time - Double(dot) * 0.2))
                    }
                }
                if let working = ChatTimeline.working(since: since, now: context.date) {
                    Text("\(doing) · \(working)").font(.app(.footnote)).monospacedDigit()
                } else if waitingFor != nil {
                    Text(doing).font(.app(.footnote))
                }
            }
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
        .accessibilityElement()
        .accessibilityLabel(ChatTimeline.working(since: since).map { "\(doing) for \($0)" } ?? doing)
    }

    /// 0…1 and back, once every 1.2 s.
    private func pulse(_ time: Double) -> Double {
        (sin(time * 2 * .pi / 1.2) + 1) / 2
    }
}

// MARK: - Empty chat

private struct EmptyChat: View {
    let desktopName: String

    var body: some View {
        VStack(spacing: 8) {
            Text("What should your desktop do?")
                .font(.app(.title).weight(.medium))
                .multilineTextAlignment(.center)
            Text(desktopName)
                .font(.app(.subheadline))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 120)
        .allowsHitTesting(false)
    }
}

/// Starter requests above the composer while the chat is empty.
private struct Suggestions: View {
    let pick: (String) -> Void

    private let items = [
        ("envelope", "Summarize my inbox"),
        ("number", "Any Slack mentions?"),
        ("bell", "Open my GitHub notifications"),
    ]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(items, id: \.1) { icon, text in
                    Button { pick(text) } label: {
                        Label {
                            Text(text)
                        } icon: {
                            Image(systemName: icon).foregroundStyle(.secondary)
                        }
                        .font(.app(.subheadline))
                    }
                    .secondaryButton()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
    }
}

// MARK: - Stage

/// What the desktop needs from the user, from agentd's `stage`: a slim banner
/// over the chat that leads to the card, the conversation or the memories.
/// Nothing shows while it's idle, working or only has a schedule coming.
/// About another conversation, it names that one and opens it.
private struct StageBanner: View {
    enum Target: Equatable {
        case item(String)
        case task(String)
        case lastAction
        case memory
        case none
    }

    struct Banner: Equatable {
        let text: String
        let icon: String
        let tint: Color
        let target: Target
        /// The conversation it's about, when it isn't the one on screen.
        var elsewhere: Elsewhere?
    }

    struct Elsewhere: Equatable {
        let id: String
        let title: String
    }

    let banner: Banner
    let tap: () -> Void

    var body: some View {
        Button(action: tap) {
            HStack(spacing: 8) {
                Image(systemName: banner.icon).foregroundStyle(banner.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(banner.text).font(.app(.subheadline).weight(.medium)).lineLimit(1)
                    if let elsewhere = banner.elsewhere {
                        Text("In “\(elsewhere.title)”")
                            .font(.app(.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.app(.caption).weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .floating(.capsule)
    }

    /// `here`: the conversation on screen; `title`: another one's title.
    static func `for`(_ status: AgentStatus?, here: String, title: (String) -> String?) -> Banner? {
        guard var banner = self.for(status) else { return nil }
        if let session = status?.stageDetail?["session"]?.string, session != here {
            banner.elsewhere = Elsewhere(id: session, title: title(session) ?? "another conversation")
        }
        return banner
    }

    static func `for`(_ status: AgentStatus?) -> Banner? {
        guard let status, let stage = status.stage else { return nil }
        let detail = status.stageDetail
        switch stage {
        case "needs_you/approval":
            let what = switch detail?["kind"]?.string {
            case "browser": "approve a change in the browser"
            case "app": "approve a change in an app"
            case "install": "approve an app install"
            case "schedule": "approve a schedule"
            case "access": "allow a site"
            case "stuck": "your task looks stuck"
            default: "approve a command"
            }
            return Banner(
                text: "Needs you: \(what)", icon: "hand.raised.fill", tint: .orange,
                target: detail?["card"]?.string.map { .item("approval-\($0)") } ?? .none)
        case "needs_you/secret":
            return Banner(
                text: "Needs you: a key or token", icon: "key.fill", tint: Theme.amber,
                target: detail?["card"]?.string.map { .item("approval-\($0)") } ?? .none)
        case "needs_you/action":
            return Banner(text: "Needs you: action needed on the desktop", icon: "hand.raised.fill", tint: .orange, target: .lastAction)
        case "problem":
            if let run = detail?["run"]?.string {
                return Banner(text: "Something went wrong", icon: "exclamationmark.triangle.fill", tint: .red, target: .task(run))
            }
            return Banner(text: "Notifications or memory upkeep are failing", icon: "exclamationmark.triangle.fill", tint: .red, target: .none)
        default:
            return nil
        }
    }
}
