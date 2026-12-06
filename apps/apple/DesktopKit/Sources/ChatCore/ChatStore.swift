import AgentAPI
import Foundation
import Observation

/// Keeps one desktop's conversations in sync: the list of them, and each
/// one's chat (`Conversation`), opened from its newest page with older pages
/// as the user scrolls up. One event stream serves them all, routed by each
/// event's `session` (reconnecting and resuming after the last one seen).
/// Sends the user's commands. A desktop from before conversations (agentd
/// before 0.16.0) has one, `main`.
@MainActor
@Observable
public final class ChatStore {
    public enum Connection: Equatable, Sendable {
        case connecting
        case live
        case offline(String)
    }

    public internal(set) var connection: Connection = .connecting
    public private(set) var status: AgentStatus?
    /// A conversation's newest page is in: the chat can show, at its end.
    public private(set) var ready = false
    /// A one-off problem to show the user (busy, network, …).
    public var notice: String?

    /// The desktop has conversations (agentd 0.16.0). false: an older one,
    /// which is only `main`. nil until it answers.
    public private(set) var conversationsAvailable: Bool?
    /// The conversations, most recently updated first (not the archived ones).
    public private(set) var sessions: [AgentSession] = []
    /// The archived conversations, once asked for (`loadArchived`).
    public private(set) var archived: [AgentSession]?
    /// Conversations open but in neither list: archived ones, before the
    /// archived list is asked for.
    private var unlisted: [String: AgentSession] = [:]
    /// How many conversations can work at the same moment.
    public private(set) var runningLimit = 3
    /// The conversation on screen, remembered on this device.
    public private(set) var selected: String

    /// The desktop has agents the user makes (agentd 0.29,
    /// docs/project-agents.md). false: an older one. nil until it answers.
    public private(set) var agentsAvailable: Bool?
    /// Every agent, the main agent first.
    public private(set) var agents: [AgentInfo] = []
    /// The desktop's room for agents.
    public private(set) var slots: AgentList.Slots?
    /// The desktop's apps an agent may be allowed to use (none: no apps, or
    /// an older agentd).
    public private(set) var desktopApps: [String] = []
    /// The agent on screen: the one whose conversation is selected. The list
    /// is its conversations; Memory, Schedules and Keys are its own.
    public private(set) var agent: String = AgentInfo.main
    /// Every agent's open cards, once asked for (`loadPending`).
    public private(set) var pending: [PendingCard]?
    /// The desktop, once `run` has it: changing agents fetches the new one's list.
    @ObservationIgnored private var client: AgentClient?
    @ObservationIgnored private var agentsGeneration = 0

    /// Each conversation's chat, made the first time it's asked for. A
    /// cache, so not observed (each one is).
    @ObservationIgnored private var conversations: [String: Conversation] = [:]
    /// The newest event applied: the stream goes on after it.
    private(set) var lastSeq = 0
    /// Where the conversation on screen is remembered (UserDefaults).
    @ObservationIgnored private let rememberedKey: String?
    /// Debounces fetching the list again.
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var archivedChanged = false

    /// Events per page: a dozen or so exchanges.
    static let pageSize = 60

    /// `remembering`: the UserDefaults key for the conversation last on screen.
    public init(remembering key: String? = nil) {
        rememberedKey = key
        selected = key.flatMap { UserDefaults.standard.string(forKey: $0) } ?? AgentSession.main
    }

    /// Events after which the status (its stage above all) is worth fetching again.
    static let changesStatus: Set<String> = [
        "settings", "task.started", "task.paused", "task.resumed", "task.finished", "approval.requested",
        "approval.resolved", "action_needed", "action.resolved", "secret.saved",
        "memory.confirmed", "memory.forgotten", "schedule.created", "schedule.updated", "schedule.deleted",
        "budget.alert", "model_key.saved", "model_key.removed",
    ]

    /// Conversations created, renamed, archived or deleted; the budget alerts.
    static let listKinds: Set<String> = ["session.created", "session.updated", "session.deleted", "budget.alert"]

    /// Agents made, changed and deleted (docs/project-agents.md).
    static let agentKinds: Set<String> = ["agent.created", "agent.updated", "agent.deleted"]

    /// What the live stream asks for: the chat, what changes the status, and
    /// what changes the list of conversations or of agents.
    static let streamed = ChatTimeline.kinds.union(changesStatus).union(listKinds).union(agentKinds)

    /// Events after which the list is worth fetching again: its states,
    /// queues and last messages change with them (rather than being worked
    /// out here). Not an action a plan covered: it changes none of them.
    nonisolated static func changesList(_ kind: String) -> Bool {
        kind.hasPrefix("session.") || kind.hasPrefix("message") || kind.hasPrefix("task.")
            || (kind.hasPrefix("approval.") && kind != "approval.plan") || kind.hasPrefix("action")
            || kind == "budget.alert"
    }

    /// The kinds that are a conversation's even without a `session` (with any
    /// event of a task): docs/conversations-and-usage.md §3.3.
    nonisolated static let conversationKinds: Set<String> = [
        "message", "step", "plan", "review", "shell", "shell.output", "action_needed", "action.resolved", "image",
        "message.queued", "message.unqueued",
    ]

    /// The conversation an event belongs to: its `session`. An older agentd
    /// sends none; then a conversation's event (a message, a task's, a
    /// card's) is `main`'s. nil: a global event (a setting, a saved key),
    /// which every conversation applies.
    public nonisolated static func conversation(of event: AgentEvent) -> String? {
        if let session = event.data["session"]?.string, !session.isEmpty { return session }
        let kind = event.kind
        if conversationKinds.contains(kind) || kind.hasPrefix("task.") || kind.hasPrefix("run.")
            || kind.hasPrefix("approval.") || event.data["task"]?.string != nil
        {
            return AgentSession.main
        }
        return nil
    }

    // MARK: Conversations

    /// A conversation's chat.
    public func conversation(_ id: String) -> Conversation {
        if let chat = conversations[id] { return chat }
        let chat = Conversation(id: id)
        chat.set(listed: sessions.first { $0.id == id }?.queued ?? [])
        conversations[id] = chat
        return chat
    }

    /// The conversation on screen.
    public var current: Conversation { conversation(selected) }

    // The conversation on screen's chat, as before conversations.
    public var timeline: ChatTimeline { current.timeline }
    public var busy: Bool { current.busy }
    public var stopping: Bool { current.stopping }
    public var loaded: Bool { current.loaded }
    public var hasOlder: Bool { current.hasOlder }
    public var oldestLoaded: Int? { current.oldestLoaded }

    /// What agentd last said about a conversation (nil: not listed, or not yet).
    public func session(_ id: String) -> AgentSession? {
        sessions.first { $0.id == id } ?? archived?.first { $0.id == id } ?? unlisted[id]
    }

    /// Shows a conversation, and remembers it for the next launch. Another
    /// agent's conversation shows that agent.
    public func select(_ id: String) {
        guard conversationsAvailable != false, id != selected else { return }
        selected = id
        if let rememberedKey { UserDefaults.standard.set(id, forKey: rememberedKey) }
        follow(id)
    }

    /// An Action needed card, in whichever conversation has it (for the take-over view).
    public func action(_ id: String?) -> Action? {
        guard let id else { return nil }
        for chat in conversations.values {
            for case .action(let action) in chat.timeline.items where action.id == id { return action }
        }
        return nil
    }

    /// The conversation (of those loaded) where a task started.
    public func conversation(startingTask task: String) -> String? {
        conversations.values.first { $0.timeline.itemID(startingTask: task) != nil }?.id
    }

    // MARK: Syncing

    /// Runs until the calling task is cancelled (e.g. the view disappears or
    /// the Tailscale session is replaced).
    public func run(client: AgentClient) async {
        while !Task.isCancelled {
            connection = .connecting
            do {
                status = try await client.status()
                self.client = client
                // The desktop answered; a quiet chat may not send an event for a while.
                connection = .live
                await refreshAgents(client: client)
                follow(selected)
                // First, so pages are asked for with or without a conversation.
                try await refreshList(client: client)
                try await load(current, client: client)
                for try await event in client.events(after: streamStart, kinds: Self.streamed) {
                    guard event.seq > lastSeq else { continue }
                    receive(event)
                    if Self.changesList(event.kind) { listChanged(event.kind, client: client) }
                    agentEvent(event, client: client)
                    if Self.changesStatus.contains(event.kind) {
                        status = try? await client.status()
                    }
                }
            } catch {
                if Task.isCancelled { break }
                connection = .offline(error.localizedDescription)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Where the stream starts: after the last event applied or, before any
    /// came, after the oldest of the newest pages loaded (each conversation
    /// skips what its own page had).
    private var streamStart: Int {
        if lastSeq > 0 { return lastSeq }
        return conversations.values.filter(\.loaded).map(\.through).min() ?? 0
    }

    /// Opens a conversation: loads its newest page, again while the desktop
    /// doesn't answer, as long as the caller waits.
    public func open(_ id: String, client: AgentClient) async {
        let chat = conversation(id)
        while !chat.loaded, !Task.isCancelled {
            // The stream's first round decides whether pages are per conversation.
            if connection == .live, conversationsAvailable != nil {
                do {
                    try await load(chat, client: client)
                    return
                } catch {}
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// A conversation's newest page, in one go: its chat appears at its end
    /// rather than filling in event by event. A load under way is joined.
    func load(_ chat: Conversation, client: AgentClient) async throws {
        if chat.loaded { return }
        if let pending = chat.newestPage { return try await pending.value }
        chat.loading()
        let session = pageSession(chat.id)
        let load = Task {
            defer { chat.newestPage = nil }
            do {
                let page = try await client.eventPage(
                    before: nil, limit: Self.pageSize, kinds: ChatTimeline.kinds, session: session)
                chat.show(newest: scoped(page, to: session))
            } catch let error as AgentError where error.statusCode == 404 {
                // agentd before 0.15.1 has no pages: the stream replays the whole log.
                chat.showStream()
            } catch {
                chat.failedLoading()
                throw error
            }
            ready = true
        }
        chat.newestPage = load
        try await load.value
    }

    /// Pages are per conversation once the desktop has them.
    private func pageSession(_ id: String) -> String? {
        conversationsAvailable == true ? id : nil
    }

    /// Only the conversation's own events and the global ones, should a page
    /// bring others.
    private func scoped(_ page: EventPage, to session: String?) -> EventPage {
        guard let session else { return page }
        let events = page.events.filter { event in Self.conversation(of: event).map { $0 == session } ?? true }
        return events.count == page.events.count ? page : EventPage(events: events, more: page.more, lastSeq: page.lastSeq)
    }

    /// The newest page of the conversation on screen, in place of what was loaded.
    func show(newest page: EventPage) {
        current.show(newest: page)
        lastSeq = page.lastSeq
        ready = true
    }

    /// An event from the live stream, to its conversation (or, a global one, to all).
    func receive(_ event: AgentEvent) {
        lastSeq = max(lastSeq, event.seq)
        guard ChatTimeline.kinds.contains(event.kind) else { return }
        if let id = Self.conversation(of: event) {
            conversations[id]?.receive(event)
        } else {
            conversations.values.forEach { $0.receive(event) }
        }
    }

    /// An older page of the conversation on screen, in front of what's loaded.
    func insert(older page: EventPage) {
        current.insert(older: page)
    }

    /// The page before the oldest one loaded of the conversation on screen.
    @discardableResult
    public func loadOlder(client: AgentClient) async -> Bool {
        await loadOlder(current, client: client)
    }

    /// The page before the oldest one loaded, put in front of it. Returns
    /// whether one came. A load already under way is joined, not repeated.
    @discardableResult
    public func loadOlder(_ chat: Conversation, client: AgentClient) async -> Bool {
        if let olderPage = chat.olderPage { return await olderPage.value }
        guard chat.hasOlder, let before = chat.oldestLoaded else { return false }
        let session = pageSession(chat.id)
        // Not tied to the caller: a page asked for by a row that scrolls away still lands.
        let load = Task {
            defer { chat.olderPage = nil }
            guard
                let page = try? await client.eventPage(
                    before: before, limit: Self.pageSize, kinds: ChatTimeline.kinds, session: session)
            else { return false }
            chat.insert(older: scoped(page, to: session))
            return true
        }
        chat.olderPage = load
        return await load.value
    }

    // MARK: Agents (docs/project-agents.md)

    /// The agent on screen, once the list is in.
    public var currentAgent: AgentInfo? { agents.first { $0.id == agent } }

    /// The agent whose conversation `id` is: the main agent's main, an
    /// agent's home, or one in the list; else `checkSelected` asks agentd.
    private func follow(_ id: String) {
        // A desktop without agents (or not known yet): everything is the main agent's.
        guard agentsAvailable == true else { return }
        if id == AgentSession.main { return use(AgentInfo.main) }
        if let homed = agents.first(where: { $0.homeSession == id }) { return use(homed.id) }
        if let known = session(id) { return use(known.agent) }
        if let client { Task { await checkSelected(client: client) } }
    }

    /// Shows an agent: its conversations in the list.
    private func use(_ id: String) {
        guard id != agent else { return }
        agent = id
        sessions = []
        archived = nil
        unlisted = unlisted.filter { $0.key == selected }
        if let client { Task { try? await refreshList(client: client) } }
    }

    /// Shows an agent: its own conversation.
    public func show(agent info: AgentInfo) {
        select(info.homeSession)
        use(info.id)
    }

    /// GET /agents. An older desktop (404) has none.
    public func refreshAgents(client: AgentClient) async {
        do {
            let list = try await client.agents()
            let before = agents
            if agents != list.agents { agents = list.agents }
            if slots != list.slots { slots = list.slots }
            if desktopApps != list.desktopApps { desktopApps = list.desktopApps }
            if agentsAvailable != true { agentsAvailable = true }
            // The agent on screen was deleted meanwhile (on another device, or while away).
            if before.contains(where: { $0.id == agent }), !list.agents.contains(where: { $0.id == agent }) {
                gone(agent)
            }
        } catch let error as AgentError where error.statusCode == 404 {
            agentsAvailable = false
            if !agents.isEmpty { agents = [] }
            slots = nil
            if !desktopApps.isEmpty { desktopApps = [] }
        } catch {}
    }

    /// An agent event, or one that changes agents' badges: the list again,
    /// ~300 ms after the last of a burst; Needs you's cards too, once shown.
    private func agentEvent(_ event: AgentEvent, client: AgentClient) {
        guard agentsAvailable == true else { return }
        let kind = event.kind
        if kind == "agent.deleted", let id = event.data["id"]?.string { gone(id) }
        let changesPending = kind.hasPrefix("approval.") || kind.hasPrefix("action") || kind == "task.finished"
        guard Self.agentKinds.contains(kind) || (Self.changesList(kind) && agents.count > 1) else { return }
        agentsGeneration += 1
        let generation = agentsGeneration
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard generation == agentsGeneration else { return }
            await refreshAgents(client: client)
            if pending != nil, changesPending { await loadPending(client: client) }
        }
    }

    /// An agent was deleted: off the list, and the main agent instead if it was on screen.
    private func gone(_ id: String) {
        guard id != AgentInfo.main else { return }
        agents.removeAll { $0.id == id }
        if agent == id {
            notice = "That agent was deleted."
            select(AgentSession.main)
            use(AgentInfo.main)
        }
    }

    /// Makes an agent (it takes a slot and starts its Chrome) and shows it.
    /// Throws with agentd's words (no slot free, the name taken).
    @discardableResult
    public func createAgent(name: String, color: String, purpose: String, client: AgentClient) async throws -> AgentInfo {
        let made = try await client.createAgent(name: name, color: color, purpose: purpose)
        if !agents.contains(where: { $0.id == made.id }) { agents.append(made) }
        show(agent: made)
        await refreshAgents(client: client)
        return made
    }

    public func updateAgent(
        _ id: String, name: String? = nil, color: String? = nil, purpose: String? = nil, allowedSites: [String]? = nil,
        apps: [String]? = nil, client: AgentClient
    ) async throws {
        let updated = try await client.updateAgent(
            id, name: name, color: color, purpose: purpose, allowedSites: allowedSites, apps: apps)
        agents = agents.map { $0.id == id ? updated : $0 }
    }

    /// Deletes an agent (`confirm`: its name, as typed). Throws with agentd's
    /// words (busy, a wrong name).
    public func deleteAgent(_ id: String, confirm: String, client: AgentClient) async throws {
        try await client.deleteAgent(id, confirm: confirm)
        agents.removeAll { $0.id == id }
        if agent == id {
            select(AgentSession.main)
            use(AgentInfo.main)
        }
        await refreshAgents(client: client)
    }

    /// Every agent's open cards, for Needs you.
    public func loadPending(client: AgentClient) async {
        do {
            let cards = try await client.pending()
            if pending != cards { pending = cards }
        } catch {
            if pending == nil { pending = [] }
        }
    }

    // MARK: The list

    /// The list of conversations, again. An older agentd (404) has only `main`.
    public func refreshList(client: AgentClient) async throws {
        let agent = self.agent
        let list: SessionList
        do {
            list = try await client.scoped(to: agent).sessions()
            // It's another agent's list by now.
            guard agent == self.agent else { return }
        } catch let error as AgentError where error.statusCode == 404 {
            conversationsAvailable = false
            if !sessions.isEmpty { sessions = [] }
            // Not remembered: the desktop may be updated later.
            selected = AgentSession.main
            return
        }
        apply(list)
        await checkSelected(client: client)
    }

    /// The list as agentd sent it, and each open conversation's queue from it.
    func apply(_ list: SessionList) {
        if sessions != list.sessions { sessions = list.sessions }
        if runningLimit != list.runningLimit { runningLimit = list.runningLimit }
        for chat in conversations.values {
            chat.set(listed: list.sessions.first { $0.id == chat.id }?.queued ?? [])
        }
        if conversationsAvailable != true { conversationsAvailable = true }
    }

    /// The conversation remembered may be gone (deleted on another device):
    /// then `main`. One that's archived isn't listed but stays.
    private func checkSelected(client: AgentClient) async {
        let id = selected
        guard session(id) == nil else { return }
        do {
            let found = try await client.session(id)
            unlisted[id] = found
            // Another agent's (a notification's, the one used last): that agent.
            if selected == id { use(found.agent) }
        } catch let error as AgentError where error.statusCode == 404 {
            if selected == id { select(AgentSession.main) }
        } catch {}
    }

    /// Fetches the list again ~300 ms after the last event that changes it.
    private func listChanged(_ kind: String, client: AgentClient) {
        guard conversationsAvailable == true else { return }
        if kind.hasPrefix("session.") { archivedChanged = true }
        listGeneration += 1
        let generation = listGeneration
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard generation == listGeneration else { return }
            try? await refreshList(client: client)
            if archived != nil, archivedChanged {
                archivedChanged = false
                await loadArchived(client: client)
            }
        }
    }

    /// The archived conversations (for the list's Archived section).
    public func loadArchived(client: AgentClient) async {
        let agent = self.agent
        do {
            let list = try await client.scoped(to: agent).sessions(archived: true).sessions
            guard agent == self.agent else { return }
            if archived != list { archived = list }
        } catch {
            if archived == nil { archived = [] }
        }
    }

    /// Selects a new conversation: an empty one if there is one, rather than
    /// adding another. Returns its id (nil: it couldn't be made).
    @discardableResult
    public func newConversation(client: AgentClient) async -> String? {
        if let blank = sessions.first(where: \.isBlank) {
            select(blank.id)
            return blank.id
        }
        do {
            let made = try await client.scoped(to: agent).createSession()
            if !sessions.contains(where: { $0.id == made.id }) { sessions.insert(made, at: 0) }
            select(made.id)
            return made.id
        } catch {
            notice = "Couldn't start a new conversation. \(Self.message(error))"
            return nil
        }
    }

    public func rename(_ id: String, to title: String, client: AgentClient) async {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, session(id)?.title != title else { return }
        change(id) { $0.title = title }  // at once; agentd's answer replaces it
        do {
            replace(try await client.updateSession(id, title: title))
        } catch {
            notice = "Couldn't rename it. \(Self.message(error))"
            try? await refreshList(client: client)
        }
    }

    /// Archives (hides from the list) or brings back a conversation.
    public func setArchived(_ archive: Bool, _ id: String, client: AgentClient) async {
        let title = session(id)?.displayTitle ?? "This conversation"
        do {
            let updated = try await client.updateSession(id, archived: archive)
            sessions.removeAll { $0.id == id }
            archived?.removeAll { $0.id == id }
            unlisted[id] = nil
            if !archive {
                sessions.insert(updated, at: 0)
            } else if archived != nil {
                archived?.insert(updated, at: 0)
            } else {
                unlisted[id] = updated
            }
            try? await refreshList(client: client)
        } catch let error as AgentError where error.statusCode == 409 {
            notice = "“\(title)” is working or waiting for you. Stop it, or answer its card, first."
        } catch {
            notice = "Couldn't \(archive ? "archive" : "unarchive") it. \(Self.message(error))"
        }
    }

    /// Deletes a conversation's history and queued messages (not `main`).
    public func delete(_ id: String, client: AgentClient) async {
        guard id != AgentSession.main else { return }
        let title = session(id)?.displayTitle ?? "This conversation"
        do {
            try await client.deleteSession(id)
            forget(id)
        } catch let error as AgentError where error.statusCode == 404 {
            forget(id)  // gone already
        } catch let error as AgentError where error.statusCode == 409 {
            notice = "“\(title)” is working or waiting for you. Stop it, or answer its card, first."
        } catch {
            notice = "Couldn't delete it. \(Self.message(error))"
        }
    }

    private func forget(_ id: String) {
        sessions.removeAll { $0.id == id }
        archived?.removeAll { $0.id == id }
        unlisted[id] = nil
        conversations[id] = nil
        if selected == id { select(sessions.first?.id ?? AgentSession.main) }
    }

    private func change(_ id: String, _ edit: (inout AgentSession) -> Void) {
        if let index = sessions.firstIndex(where: { $0.id == id }) { edit(&sessions[index]) }
        if let index = archived?.firstIndex(where: { $0.id == id }) { edit(&archived![index]) }
        if var session = unlisted[id] {
            edit(&session)
            unlisted[id] = session
        }
    }

    private func replace(_ session: AgentSession) {
        change(session.id) { $0 = session }
    }

    // MARK: Finding a row

    /// Where the chat row a notification points to (`approval-<id>`,
    /// `action-<id>`) stands.
    public enum Lookup: Equatable, Sendable {
        /// Waiting for the user: scroll to it.
        case waiting
        /// In the chat, but answered or expired.
        case settled
        /// Nowhere in the chat's history.
        case missing
        /// The desktop didn't answer in time, so the chat may not be current.
        case unreachable
    }

    /// Finds the row a notification points to, in a conversation (the one on
    /// screen by default). After the app was suspended the chat is behind,
    /// so it first waits until it's current: the row arrives on the stream,
    /// or the stream has applied every chat event the desktop had when
    /// asked. Only then does it page back, since the row is older than
    /// what's loaded. `connecting` bounds the wait for the connection
    /// (Tailscale starts after a cold launch), `catchingUp` the wait after it.
    public func locate(
        _ itemID: String, in id: String? = nil, client: AgentClient,
        connecting: Duration = .seconds(45), catchingUp: Duration = .seconds(15)
    ) async -> Lookup {
        let chat = conversation(id ?? selected)
        return await locate(
            itemID, in: chat, connecting: connecting, catchingUp: catchingUp, poll: .milliseconds(250),
            newestChatSeq: {
                try await client.eventPage(
                    before: nil, limit: 1, kinds: ChatTimeline.kinds, session: self.pageSession(chat.id)
                ).events.last?.seq ?? 0
            },
            older: { await self.loadOlder(chat, client: client) })
    }

    func locate(
        _ itemID: String, in chat: Conversation? = nil, connecting: Duration, catchingUp: Duration, poll: Duration,
        newestChatSeq: () async throws -> Int, older: () async -> Bool
    ) async -> Lookup {
        let chat = chat ?? current
        let clock = ContinuousClock()
        var deadline = clock.now.advanced(by: connecting)
        var connected = false
        var newest: Int?
        while !holds(itemID, chat) {
            if Task.isCancelled { return .unreachable }
            if connection == .live, chat.loaded {
                if !connected {
                    connected = true
                    deadline = clock.now.advanced(by: catchingUp)
                }
                if newest == nil { newest = try? await newestChatSeq() }
                if let newest, max(lastSeq, chat.through) >= newest { break }
            }
            if clock.now >= deadline { return .unreachable }
            try? await Task.sleep(for: poll)
        }
        // The chat is current and the row isn't in it: it's older than what's loaded.
        while !holds(itemID, chat) {
            if Task.isCancelled { return .unreachable }
            guard await older() else { return chat.hasOlder ? .unreachable : .missing }
        }
        return chat.timeline.visibleItems.contains { $0.id == itemID } ? .waiting : .settled
    }

    private func holds(_ itemID: String, _ chat: Conversation) -> Bool {
        chat.timeline.items.contains { $0.id == itemID }
    }

    // MARK: Commands

    /// Sends a message to the conversation on screen.
    @discardableResult
    public func send(_ text: String, images: [String] = [], client: AgentClient) async -> Bool {
        await send(text, images: images, to: selected, client: client)
    }

    /// Sends a message, with the ids of the photos uploaded for it: it starts
    /// a task, or (agentd 0.16.0) waits its turn behind the one running,
    /// shown as a queued bubble at once. Whether it went.
    @discardableResult
    public func send(_ text: String, images: [String] = [], to id: String, client: AgentClient) async -> Bool {
        let chat = conversation(id)
        do {
            let sent =
                conversationsAvailable == true
                ? try await client.send(text, session: id, images: images) : try await client.send(text)
            if case .queued(let queued, _) = sent {
                chat.list(queued: QueuedMessage(id: queued, text: text, images: images))
            }
            return true
        } catch let error as AgentError where error.statusCode == 404 && conversationsAvailable == true {
            notice = "This conversation was archived or deleted on another device."
        } catch let error as AgentError where error.statusCode == 409 {
            // agentd 0.20.0: no key for the chat model's provider yet. The
            // message waits in the composer while the chat asks for the key.
            await refreshStatus(client: client)
            guard status?.needsModelKey != nil else {
                handle(error)
                return false
            }
            if chat.draft.isEmpty { chat.draft = text }
            notice = Self.message(error)
        } catch {
            handle(error)
        }
        return false
    }

    /// Adds photos (as picked, pasted or dropped: HEIC, JPEG, PNG…) to the
    /// message being written in a conversation: each is shrunk off the main
    /// thread, then uploaded (docs/photos.md). One that can't be read or
    /// uploaded comes off again, with a notice.
    public func attach(_ images: [Data], to id: String, client: AgentClient) async {
        let chat = conversation(id)
        let room = max(0, Photos.perMessage - chat.photos.count)
        if images.count > room { notice = "A message takes \(Photos.perMessage) photos at most." }
        // Each shows at once, as a placeholder; then they're done one by one
        // (small uploads: a few hundred kB each).
        var jobs: [(DraftPhoto.ID, Data)] = []
        for image in images.prefix(room) {
            let photo = DraftPhoto()
            chat.photos.append(photo)
            jobs.append((photo.id, image))
        }
        for (photo, image) in jobs {
            do {
                let jpeg = try await Task.detached(priority: .userInitiated) { try Photos.jpeg(from: image) }.value
                chat.update(photo) { $0.jpeg = jpeg }
                let uploaded = try await client.upload(photo: jpeg)
                chat.update(photo) { $0.uploaded = uploaded }
            } catch {
                chat.photos.removeAll { $0.id == photo }
                notice = Self.message(error)
            }
        }
    }

    /// Takes a photo off the message being written (its ✕).
    public func detach(_ photo: DraftPhoto.ID, from id: String) {
        conversation(id).photos.removeAll { $0.id == photo }
    }

    /// Takes a queued message out of the queue (its ✕). Gone already
    /// (started, or removed elsewhere) is fine.
    public func remove(_ message: QueuedMessage, from id: String, client: AgentClient) async {
        let chat = conversation(id)
        chat.hide(queued: message.id)
        do {
            try await client.unqueue(message.id, session: id)
        } catch let error as AgentError where error.statusCode == 404 {
        } catch {
            chat.hide(queued: message.id, false)
            notice = "Couldn't remove it. \(Self.message(error))"
        }
    }

    /// Stops a conversation's task, the one on screen by default (or gives up
    /// on its card), and drops its queued messages.
    public func stop(_ id: String? = nil, client: AgentClient) async {
        let chat = conversation(id ?? selected)
        // Show it at once; agentd confirms with task.stopping, then task.finished.
        chat.markStopping()
        do {
            if conversationsAvailable == true {
                try await client.stop(session: chat.id)
            } else {
                try await client.stop()
            }
            // Dropped: their message.unqueued events follow.
            chat.queue.forEach { chat.hide(queued: $0.id) }
        } catch let error as AgentError where error.statusCode == 404 && conversationsAvailable == true {
            notice = "This conversation was deleted on another device."
        } catch {
            handle(error)
        }
    }

    /// `plan`: the user's version of a plan card's steps, when they changed
    /// it; `note`: what they added to a plan card, with either answer.
    /// Returns agentd's reason when it refused a plan card's answer (a 400:
    /// an empty step, too many, a need the card didn't have), for the card to
    /// show rather than a notice.
    @discardableResult
    public func answer(
        _ approval: Approval, approved: Bool, text: String? = nil, plan: [PlanEdit]? = nil, forTask: Bool = false,
        note: String? = nil, client: AgentClient
    ) async -> String? {
        var refused: String?
        await attempt(onGone: { $0.conversations.values.forEach { $0.expire(approval: approval.id) } }) {
            do {
                try await client.answer(
                    approval: approval.id, approved: approved, text: text, plan: plan, forTask: forTask, note: note)
            } catch let error as AgentError where error.statusCode == 400 && approval.plan != nil {
                refused = Self.message(error)
            }
        }
        return refused
    }

    public func resolve(_ action: Action, done: Bool, client: AgentClient) async {
        await attempt(onGone: { $0.conversations.values.forEach { $0.expire(action: action.id) } }) {
            try await client.resolve(action: action.id, done: done)
        }
    }

    /// Saves the key a request card asked for; the waiting task carries on.
    /// Returns whether it was saved.
    @discardableResult
    public func save(secret value: String, for approval: Approval, client: AgentClient) async -> Bool {
        guard let request = approval.secret else { return false }
        do {
            let saved = try await client.saveSecret(
                name: request.name, value: value, label: request.label, approval: approval.id)
            if saved.busy {
                notice = "Saved. Your desktop is busy with another request; tap Continue when it's done."
            }
            return true
        } catch let error as AgentError where error.statusCode == 400 {
            if case .http(_, let message) = error { notice = "Couldn't save it: \(message)" }
            return false
        } catch {
            notice = "Couldn't save it: \(error.localizedDescription)"
            return false
        }
    }

    /// Changes the model, browser actions, Pixel input, the effort or
    /// checkpoints on long tasks. Returns
    /// what went wrong, for the screen that asked to show (nil: saved). The
    /// status is read again either way, so controls show what the desktop has.
    @discardableResult
    public func updateSettings(
        model: String? = nil, allowActions: Bool? = nil, pixelInput: Bool? = nil, effort: String? = nil,
        checkpoints: Bool? = nil, client: AgentClient
    ) async -> String? {
        var problem: String?
        do {
            _ = try await client.updateSettings(
                model: model, allowActions: allowActions, pixelInput: pixelInput, effort: effort,
                checkpoints: checkpoints)
        } catch {
            problem = "Couldn't save the setting. \(Self.message(error))"
        }
        await refreshStatus(client: client)
        return problem
    }

    /// Turns Auto approve on (for the revision the user reviewed) or off.
    /// Returns what went wrong, as `updateSettings` does.
    @discardableResult
    public func setAutoApprove(_ enabled: Bool, expectedVersion: String?, client: AgentClient) async -> String? {
        var problem: String?
        do {
            _ = try await client.setAutoApprove(enabled, expectedVersion: expectedVersion)
        } catch {
            problem = "Couldn't turn Auto approve \(enabled ? "on" : "off"). \(Self.message(error))"
        }
        await refreshStatus(client: client)
        return problem
    }

    /// Sets the monthly budget, or removes it (nil). Returns what went wrong,
    /// as `updateSettings` does.
    @discardableResult
    public func setMonthlyBudget(_ usd: Double?, client: AgentClient) async -> String? {
        var problem: String?
        do {
            try await client.setMonthlyBudget(usd)
        } catch {
            problem = "Couldn't save the budget. \(Self.message(error))"
        }
        await refreshStatus(client: client)
        return problem
    }

    /// Saves a provider's key (agentd 0.20.0). Returns what went wrong (nil:
    /// saved), in agentd's words when the provider refused it. A key saved
    /// without the provider being asked says so in a notice.
    public func saveModelKey(_ value: String, for provider: ProviderRef, client: AgentClient) async -> String? {
        var problem: String?
        do {
            let saved = try await client.saveModelKey(provider: provider.id, value: value)
            if !saved.checked {
                notice = "Saved. \(provider.name) couldn't be asked whether it takes the key; your next message will tell."
            }
        } catch let error as AgentError where error.statusCode == 400 {
            problem = Self.message(error)
        } catch {
            problem = "Couldn't save the key. \(Self.message(error))"
        }
        await refreshStatus(client: client)
        return problem
    }

    /// Removes the key pasted in an app; returns what went wrong, as
    /// `updateSettings` does.
    public func removeModelKey(for provider: ProviderRef, client: AgentClient) async -> String? {
        var problem: String?
        do {
            try await client.deleteModelKey(provider: provider.id)
        } catch {
            problem = "Couldn't remove the key. \(Self.message(error))"
        }
        await refreshStatus(client: client)
        return problem
    }

    /// Keeps the last status when the desktop doesn't answer.
    private func refreshStatus(client: AgentClient) async {
        if let fresh = try? await client.status() { status = fresh }
    }

    /// agentd's own words for an error it answered with.
    public static func message(_ error: Error) -> String {
        if case .http(_, let message)? = error as? AgentError, !message.isEmpty { return message }
        return error.localizedDescription
    }

    private func attempt(onGone: ((ChatStore) -> Void)? = nil, _ work: () async throws -> Void) async {
        do {
            try await work()
        } catch let error as AgentError where error.statusCode == 404 && onGone != nil {
            onGone?(self)
            notice = "That request has expired."
        } catch {
            handle(error)
        }
    }

    private func handle(_ error: Error) {
        guard let error = error as? AgentError, error.statusCode == 409 else {
            notice = error.localizedDescription
            return
        }
        if conversationsAvailable == true {
            // agentd 0.16.0 queues; only answering a card while another of
            // the same conversation resumes is refused, for a moment.
            notice = "Your desktop is busy with another request in this conversation. Try again in a moment."
        } else {
            // An older desktop runs one task at a time.
            notice = "Your desktop is busy with another request. Stop it first."
        }
    }
}
