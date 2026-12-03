import AgentAPI
import ChatCore
import SwiftUI

/// Agents the user makes, one per project (docs/project-agents.md): each
/// with its own conversations, memory, schedules, keys and Chrome. Here:
/// their colours, New agent, an agent's own page, and Needs you (every
/// agent's open cards).

/// agentd's colours, drawn as the web app draws them.
enum AgentColors {
    static func color(_ name: String?) -> Color {
        switch name {
        case "red": Color(hex: 0xD64545)
        case "orange": Color(hex: 0xE8762B)
        case "amber": Color(hex: 0xD99A0B)
        case "yellow": Color(hex: 0xC9B200)
        case "lime": Color(hex: 0x7FAE1F)
        case "green": Color(hex: 0x2F9E5B)
        case "teal": Color(hex: 0x1F9E93)
        case "cyan": Color(hex: 0x1A9CC4)
        case "blue": Color(hex: 0x3B6FD8)
        case "indigo": Color(hex: 0x5A55D6)
        case "purple": Color(hex: 0x8B4FD0)
        case "pink": Color(hex: 0xD24F93)
        // The main agent has none of its own.
        default: Color(light: 0x9AA5AB, dark: 0x6F7B82)
        }
    }

    /// A colour no agent has yet (the first, if all are taken).
    static func free(among agents: [AgentInfo]) -> String {
        let taken = Set(agents.compactMap(\.color))
        return AgentInfo.colors.first { !taken.contains($0) } ?? AgentInfo.colors[0]
    }
}

/// The dot an agent is drawn with.
struct AgentDot: View {
    let color: String?
    var size: CGFloat = 8

    var body: some View {
        Circle().fill(AgentColors.color(color)).frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// agentd's colours to pick from, as dots; the one picked ringed. One row
/// where it fits (a Mac sheet); two on an iPhone, whose form row is narrower
/// than twelve dots and would cut off the first and last.
struct AgentColorPicker: View {
    @Binding var selection: String

    var body: some View {
        let colors = AgentInfo.colors
        let half = (colors.count + 1) / 2
        ViewThatFits(in: .horizontal) {
            row(colors)
            VStack(alignment: .leading, spacing: 8) {
                row(Array(colors.prefix(half)))
                row(Array(colors.dropFirst(half)))
            }
        }
    }

    private func row(_ colors: [String]) -> some View {
        HStack(spacing: 8) {
            ForEach(colors, id: \.self) { color in
                Button {
                    selection = color
                } label: {
                    Circle()
                        .fill(AgentColors.color(color))
                        .frame(width: 20, height: 20)
                        .padding(3)
                        .overlay {
                            if selection == color { Circle().strokeBorder(.primary, lineWidth: 2) }
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(color.capitalized)
                .accessibilityAddTraits(selection == color ? .isSelected : [])
            }
        }
    }
}

/// The name agentd would refuse, in words (it checks again); nil when it's fine.
private func nameProblem(_ name: String, among agents: [AgentInfo], except id: String? = nil) -> String? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "Give it a name." }
    if trimmed.count > 40 { return "A name is at most 40 characters." }
    if trimmed.contains(where: \.isNewline) { return "A name is one line." }
    if agents.contains(where: { $0.id != id && $0.name.lowercased() == trimmed.lowercased() }) {
        return "There's already an agent named \(trimmed)."
    }
    return nil
}

/// agentd's words from a refusal (a name taken, no slot free).
private func words(_ error: any Error) -> String {
    if case .http(_, let message) = error as? AgentError { return message }
    return error.localizedDescription
}

// MARK: - New agent

/// "New agent": a name, a colour and what it's for. Making it starts its
/// Chrome and opens its own conversation.
struct NewAgentSheet: View {
    let store: ChatStore
    let client: AgentClient
    @State private var name = ""
    @State private var color = ""
    @State private var purpose = ""
    @State private var making = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    private var slots: AgentList.Slots { store.slots ?? AgentList.Slots(total: 0, free: 0) }

    var body: some View {
        GroupedForm {
            if slots.free == 0 {
                Section {
                    Text(
                        slots.total == 0
                            ? "This desktop has no room for agents: its deployment sets agentd_agent_slots to 0."
                            : "All \(slots.total) of this desktop's agent slots are in use. Delete an agent to make another."
                    )
                    .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    TextField("Name, like Research", text: $name)
                    TextField("What it's for, like Market research for Acme", text: $purpose)
                } footer: {
                    Text("It's told what it's for, and it's how the main agent will know which agent does what.")
                        .sectionFooter()
                }
                Section("Colour") {
                    AgentColorPicker(selection: $color)
                }
                Section {
                    EmptyView()
                } footer: {
                    Text(
                        "An agent for one project: its own conversations, memory, schedules and keys, and a Chrome of its own, so it signs in to that project's accounts and no others. \(slots.free) of \(slots.total) slots are free."
                    )
                    .sectionFooter()
                }
            }
            if let problem {
                Section { Text(problem).foregroundStyle(.red) }
            }
        }
        .navigationTitle("New agent")
        .inlineTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if making {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Make") { Task { await make() } }.disabled(slots.free == 0)
                }
            }
        }
        .onAppear { if color.isEmpty { color = AgentColors.free(among: store.agents) } }
    }

    private func make() async {
        if let wrong = nameProblem(name, among: store.agents) {
            problem = wrong
            return
        }
        making = true
        defer { making = false }
        do {
            try await store.createAgent(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines), color: color,
                purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines), client: client)
            dismiss()
        } catch {
            problem = words(error)
        }
    }
}

// MARK: - An agent's page

/// An agent's own page: its browser (to sign in to its accounts), what it's
/// called and for, and Delete (its name typed).
struct AgentSheet: View {
    let agent: AgentInfo
    let store: ChatStore
    let client: AgentClient
    @State private var name = ""
    @State private var color = ""
    @State private var purpose = ""
    @State private var browser: String?
    @State private var sites: [String] = []
    @State private var newSite = ""
    @State private var apps: [String] = []
    @State private var typed = ""
    @State private var busy = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
        @Environment(\.openWindow) private var openWindow
    #endif

    private var changed: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines) != agent.name || color != (agent.color ?? "")
            || purpose.trimmingCharacters(in: .whitespacesAndNewlines) != agent.purpose
    }

    private var confirmed: Bool {
        typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == agent.name.lowercased()
    }

    var body: some View {
        GroupedForm {
            Section {
                LabeledContent("Its Chrome") {
                    switch browser {
                    case "up": Text("Running")
                    case "down": Text("Not answering").foregroundStyle(.red)
                    default: ProgressView().controlSize(.small)
                    }
                }
                Button("Open its browser on the desktop") { Task { await openBrowser() } }
            } header: {
                Text("Its browser")
            } footer: {
                Text(
                    "\(agent.name) has a Chrome of its own, with its own sign-ins and cookies. Open it on the desktop to sign in to this project's accounts (a Gmail of its own, say). The main agent's Chrome and the other agents' never see them."
                )
                .sectionFooter()
            }
            if !store.desktopApps.isEmpty {
                Section {
                    ForEach(store.desktopApps, id: \.self) { app in
                        Toggle(
                            app,
                            isOn: Binding(
                                get: { apps.contains(app) },
                                set: { on in Task { await setApp(app, on: on) } })
                        )
                        .disabled(busy)
                    }
                } header: {
                    Text("Desktop apps it may use")
                } footer: {
                    Text(
                        "\(agent.name) may read the windows of the apps you turn on and ask to use them: every click and keystroke still asks you on a card, or comes under a plan you approve. These apps are signed in to your own accounts, not only this project's, so \(agent.name) sees what's in them."
                    )
                    .sectionFooter()
                }
            }
            Section {
                ForEach(sites, id: \.self) { site in
                    HStack {
                        Text(site).font(.app(.body).monospaced())
                        Spacer()
                        Button("Remove", role: .destructive) { Task { await setSites(sites.filter { $0 != site }) } }
                            .buttonStyle(.borderless)
                            .disabled(busy)
                    }
                }
                HStack {
                    TextField("Another site, like mail.google.com", text: $newSite)
                        .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                        #endif
                        .onSubmit { addSite() }
                    Button("Allow", action: addSite)
                        .disabled(newSite.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
            } header: {
                Text("May act without asking on")
            } footer: {
                Text(
                    "On these sites, \(agent.name) clicks, types and presses keys without a card first, in its conversations and the main agent's jobs (not its scheduled tasks), also after it has read a page or an email. Each site covers the rest of its domain. Only its own Chrome, so only this project's accounts. Commands, keys and anything else still ask."
                )
                .sectionFooter()
            }
            Section("About it") {
                TextField("Name", text: $name)
                TextField("What it's for", text: $purpose)
                AgentColorPicker(selection: $color)
            }
            Section {
                TextField("Type \(agent.name) to delete it", text: $typed)
                    .autocorrectionDisabled()
                Button("Delete \(agent.name)", role: .destructive) { Task { await delete() } }
                    .disabled(!confirmed || busy)
            } header: {
                Text("Delete")
            } footer: {
                Text(
                    "Deleting \(agent.name) deletes its conversations, memory, schedules and keys, and its Chrome's profile with every sign-in in it. It can't be undone."
                )
                .sectionFooter()
            }
            if let problem {
                Section { Text(problem).foregroundStyle(.red) }
            }
        }
        .navigationTitle(agent.name)
        .inlineTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await save() } }.disabled(!changed || busy)
            }
        }
        .onAppear {
            name = agent.name
            color = agent.color ?? AgentColors.free(among: store.agents)
            purpose = agent.purpose
            sites = agent.allowedSites
            apps = agent.apps
        }
        .task {
            browser = (try? await client.agentInfo(agent.id))?.browser ?? "down"
        }
    }

    private func save() async {
        if let wrong = nameProblem(name, among: store.agents, except: agent.id) {
            problem = wrong
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await store.updateAgent(
                agent.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), color: color,
                purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines), client: client)
            problem = nil
            dismiss()
        } catch {
            problem = words(error)
        }
    }

    private func addSite() {
        let site = newSite.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !site.isEmpty, !sites.contains(site) else { return }
        Task {
            if await setSites(sites + [site]) { newSite = "" }
        }
    }

    /// Saves the allowance at once; agentd checks each site. Whether it took.
    @discardableResult
    private func setSites(_ next: [String]) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await store.updateAgent(agent.id, allowedSites: next, client: client)
            sites = store.agents.first { $0.id == agent.id }?.allowedSites ?? next
            problem = nil
            return true
        } catch {
            problem = words(error)
            return false
        }
    }

    /// Turns an app on or off, saved at once: the whole list, in the
    /// desktop's order (agentd checks each name).
    private func setApp(_ app: String, on: Bool) async {
        let next = store.desktopApps.filter { $0 == app ? on : apps.contains($0) }
        busy = true
        defer { busy = false }
        do {
            try await store.updateAgent(agent.id, apps: next, client: client)
            apps = store.agents.first { $0.id == agent.id }?.apps ?? next
            problem = nil
        } catch {
            problem = words(error)
        }
    }

    private func openBrowser() async {
        do {
            try await client.agentBrowserFront(agent.id)
            #if os(macOS)
                openWindow(id: DesktopSession.desktopWindow)
            #else
                problem = nil
            #endif
        } catch {
            problem = words(error)
        }
    }

    private func delete() async {
        busy = true
        defer { busy = false }
        do {
            try await store.deleteAgent(agent.id, confirm: typed.trimmingCharacters(in: .whitespacesAndNewlines), client: client)
            dismiss()
        } catch {
            problem = words(error)
        }
    }
}

// MARK: - Needs you

/// Every agent's open cards, newest first, by agent. A card opens its
/// conversation, where it's answered.
struct NeedsYouView: View {
    let store: ChatStore
    let client: AgentClient
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private static let words: [String: String] = [
        "shell": "A command to approve", "browser": "A step in the browser to approve",
        "app": "A step in an app to approve", "secret": "A key it needs", "access": "A site it needs",
        "plan": "A plan to approve", "stuck": "It may be stuck", "action": "Needs you on the desktop",
        "install": "An app to install",
    ]

    /// The cards, by agent, in the order the agents are listed.
    private var groups: [(agent: AgentInfo?, id: String, cards: [PendingCard])] {
        let cards = store.pending ?? []
        let ids = cards.reduce(into: [String]()) { if !$0.contains($1.agent) { $0.append($1.agent) } }
        return ids.map { id in (store.agents.first { $0.id == id }, id, cards.filter { $0.agent == id }) }
    }

    var body: some View {
        GroupedList {
            if store.pending?.isEmpty == true {
                Section {
                    Text("Nothing needs you. When any agent asks for your OK, a key or a hand on the desktop, it's here.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(groups, id: \.id) { group in
                Section {
                    ForEach(group.cards) { card in
                        Button {
                            open(card.session)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.words[card.kind] ?? "Waiting for you").font(.app(.body).weight(.medium))
                                if let summary = card.summary { Text(summary).foregroundStyle(.secondary) }
                                Text(card.created, style: .relative).font(.app(.caption)).foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack(spacing: 6) {
                        AgentDot(color: group.agent?.color)
                        Text(group.agent.map { $0.isMain ? "Main agent" : $0.name } ?? group.cards.first?.agentName ?? "An agent")
                    }
                }
            }
        }
        .overlay { if store.pending == nil { ProgressView() } }
        .navigationTitle("Needs you")
        .inlineTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
        }
        .task { await store.loadPending(client: client) }
    }
}
