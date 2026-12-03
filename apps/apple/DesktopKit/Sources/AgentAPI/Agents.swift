import Foundation

/// An agent the user made, one per project (docs/project-agents.md, agentd
/// 0.29): its own conversations, memory, schedules, keys and Chrome. The main
/// agent, the desktop's own, is one too (`main`).
public struct AgentInfo: Decodable, Sendable, Equatable, Identifiable, Hashable {
    public static let main = "main"

    public let id: String
    public let name: String
    /// One of agentd's colours (`AgentInfo.colors`); nil for the main agent.
    public let color: String?
    /// What the user said it's for.
    public let purpose: String
    /// The conversation it opens on (`main` for the main agent).
    public let homeSession: String
    /// Over all its conversations, as a conversation's: working › waiting ›
    /// paused › queued › idle.
    public let state: AgentSession.State
    /// What it waits on the user for, in one of its conversations (nil: nothing).
    public let needsYou: String?
    /// Its slot on the desktop (nil for the main agent).
    public let slot: Int?
    /// Whether its Chrome answers ("up", "down"); nil when not asked.
    public let browser: String?
    public let costToday: Double
    /// Sites it may click, type and press keys on without asking (§7.3).
    public let allowedSites: [String]
    /// The desktop's apps it may use (Slack, say; `AgentList.desktopApps`).
    /// Empty for the main agent too, which uses every one.
    public let apps: [String]

    /// agentd's colours (agents.rs), in its order.
    public static let colors = [
        "red", "orange", "amber", "yellow", "lime", "green", "teal", "cyan", "blue", "indigo", "purple", "pink",
    ]

    public var isMain: Bool { id == Self.main }

    /// Needs the user: a card or Action needed in one of its conversations.
    public var needsUser: Bool { state == .waiting || needsYou != nil }

    enum CodingKeys: String, CodingKey {
        case id, name, color, purpose, state, slot, browser
        case homeSession = "home_session"
        case needsYou = "needs_you"
        case costToday = "cost_today"
        case allowance, apps
    }

    public init(
        id: String, name: String, color: String? = nil, purpose: String = "", homeSession: String,
        state: AgentSession.State = .idle, needsYou: String? = nil, slot: Int? = nil, browser: String? = nil,
        costToday: Double = 0, allowedSites: [String] = [], apps: [String] = []
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.purpose = purpose
        self.homeSession = homeSession
        self.state = state
        self.needsYou = needsYou
        self.slot = slot
        self.browser = browser
        self.costToday = costToday
        self.allowedSites = allowedSites
        self.apps = apps
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color)
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? ""
        homeSession = try c.decodeIfPresent(String.self, forKey: .homeSession) ?? AgentSession.main
        state = AgentSession.State(rawValue: try c.decodeIfPresent(String.self, forKey: .state) ?? "") ?? .idle
        needsYou = try c.decodeIfPresent(String.self, forKey: .needsYou)
        slot = try c.decodeIfPresent(Int.self, forKey: .slot)
        browser = try c.decodeIfPresent(String.self, forKey: .browser)
        costToday = try c.decodeIfPresent(Double.self, forKey: .costToday) ?? 0
        struct Allowance: Decodable { let sites: [String]? }
        allowedSites = (try? c.decodeIfPresent(Allowance.self, forKey: .allowance))??.sites ?? []
        // null for the main agent; missing from an older agentd.
        apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
    }
}

/// GET /agents: every agent, the main agent first, and the desktop's room for more.
public struct AgentList: Decodable, Sendable, Equatable {
    public struct Slots: Decodable, Sendable, Equatable {
        public let total: Int
        public let free: Int

        public init(total: Int, free: Int) {
            self.total = total
            self.free = free
        }
    }

    public let agents: [AgentInfo]
    public let slots: Slots
    /// The desktop's apps an agent may be allowed to use (Slack, Mousepad).
    /// None on a desktop without them, or from an older agentd.
    public let desktopApps: [String]

    enum CodingKeys: String, CodingKey {
        case agents, slots
        case desktopApps = "desktop_apps"
    }

    public init(agents: [AgentInfo], slots: Slots, desktopApps: [String] = []) {
        self.agents = agents
        self.slots = slots
        self.desktopApps = desktopApps
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agents = try c.decode([AgentInfo].self, forKey: .agents)
        slots = try c.decode(Slots.self, forKey: .slots)
        desktopApps = try c.decodeIfPresent([String].self, forKey: .desktopApps) ?? []
    }
}

/// An open card of any agent's, for Needs you.
public struct PendingCard: Decodable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    /// shell, browser, app, secret, access, plan, stuck, install, or action (Action needed).
    public let kind: String
    public let task: String
    public let session: String
    public let agent: String
    public let agentName: String?
    public let created: Date
    /// What it's about, in a line (redacted).
    public let summary: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, task, session, agent, created, summary
        case agentName = "agent_name"
    }

    public init(
        id: String, kind: String, task: String, session: String, agent: String, agentName: String?,
        created: Date, summary: String?
    ) {
        self.id = id
        self.kind = kind
        self.task = task
        self.session = session
        self.agent = agent
        self.agentName = agentName
        self.created = created
        self.summary = summary
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "shell"
        task = try c.decodeIfPresent(String.self, forKey: .task) ?? ""
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? AgentSession.main
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? AgentInfo.main
        agentName = try c.decodeIfPresent(String.self, forKey: .agentName)
        created = Date(timeIntervalSince1970: try c.decodeIfPresent(Double.self, forKey: .created) ?? 0)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
    }
}

// MARK: - Agents

extension AgentClient {
    /// This client for one agent's conversations, memory, schedules and keys
    /// (the main agent's: as it is).
    public func scoped(to agent: String) -> AgentClient {
        var client = self
        client.agent = agent == AgentInfo.main ? nil : agent
        return client
    }

    /// `agent=` for an agent the user made; nothing for the main agent, so
    /// an older desktop gets the requests it knows.
    var agentQuery: [URLQueryItem] {
        agent.map { [URLQueryItem(name: "agent", value: $0)] } ?? []
    }

    /// Every agent, the main agent first. agentd before 0.29 answers 404.
    /// `browser`: whether each one's Chrome answers, too (slower).
    public func agents(browser: Bool = false) async throws -> AgentList {
        try await get("/api/v1/agents", query: browser ? [URLQueryItem(name: "browser", value: "1")] : [])
    }

    /// One agent, with whether its Chrome answers. 404 when it's deleted.
    public func agentInfo(_ id: String) async throws -> AgentInfo {
        try await get("/api/v1/agents/\(id)")
    }

    /// A new agent: it takes a free slot and starts its Chrome. 409 when no
    /// slot is free or the name is taken; 400 for a bad name or colour.
    public func createAgent(name: String, color: String, purpose: String) async throws -> AgentInfo {
        struct Body: Encodable {
            let name: String
            let color: String
            let purpose: String
        }
        return try await post("/api/v1/agents", body: Body(name: name, color: color, purpose: purpose))
    }

    /// Renames, recolours, rewrites what it's for, sets the sites it may act
    /// on without asking (`allowedSites`, §7.3), or the desktop apps it may
    /// use (`apps`: the whole list, in place of the last; 400 for the main agent).
    public func updateAgent(
        _ id: String, name: String? = nil, color: String? = nil, purpose: String? = nil, allowedSites: [String]? = nil,
        apps: [String]? = nil
    ) async throws -> AgentInfo {
        struct Allowance: Encodable { let sites: [String] }
        struct Body: Encodable {
            let name: String?
            let color: String?
            let purpose: String?
            let allowance: Allowance?
            let apps: [String]?
        }
        return try await send(
            "PATCH", "/api/v1/agents/\(id)",
            body: Body(
                name: name, color: color, purpose: purpose, allowance: allowedSites.map(Allowance.init), apps: apps))
    }

    /// Deletes an agent and everything of its. `confirm`: its name, as the
    /// user typed it (400 otherwise). 409 while it works or waits on a card.
    public func deleteAgent(_ id: String, confirm: String) async throws {
        try await perform("DELETE", "/api/v1/agents/\(id)", body: ["confirm": confirm])
    }

    /// Brings an agent's Chrome to the front of the desktop's screen.
    public func agentBrowserFront(_ id: String) async throws {
        try await perform("POST", "/api/v1/agents/\(id)/browser/front", body: [String: String]())
    }

    /// Take over: a conversation's own Chrome (its agent's) and tab in front
    /// of the desktop's screen, the tab an Action needed card kept if
    /// `action` says which. agentd before 0.29 answers 404.
    public func sessionBrowserFront(_ session: String, action: String? = nil) async throws {
        try await perform(
            "POST", "/api/v1/sessions/\(session)/browser/front", body: action.map { ["action": $0] } ?? [:])
    }

    /// Every agent's open cards, newest first.
    public func pending() async throws -> [PendingCard] {
        struct Reply: Decodable { let cards: [PendingCard] }
        let reply: Reply = try await get("/api/v1/pending")
        return reply.cards
    }
}
