import Foundation
import Testing

@testable import AgentAPI
@testable import ChatCore

/// Agents the user makes (agentd 0.29, docs/project-agents.md): what agentd
/// says about them, a client scoped to one, and the store following the
/// agent whose conversation is open.

private let statusBody = """
    {"desktop":"neo-agent","busy":false,"settings":{"model":"m","allow_actions":true},"last_seq":40,
     "known_models":["m"],"shell_tool":true,"version":"0.29.0"}
    """

private let agentsBody = """
    {"agents":[
      {"id":"main","name":"Main","color":null,"purpose":"","slot":null,"home_session":"main","state":"idle",
       "needs_you":null,"jobs":0,"last":null,"cost_today":0.12,"allowance":{},"browser":null},
      {"id":"a1","name":"Research","color":"teal","purpose":"Acme","slot":1,"home_session":"h1","state":"waiting",
       "needs_you":"approval","jobs":0,"last":null,"cost_today":0,"allowance":{},"browser":"up"}],
     "slots":{"total":5,"free":4}}
    """

@Test func agentsAndTheirCardsDecode() throws {
    let list = try JSONDecoder().decode(AgentList.self, from: Data(agentsBody.utf8))
    #expect(list.slots == AgentList.Slots(total: 5, free: 4))
    #expect(list.agents.map(\.id) == ["main", "a1"])
    #expect(list.agents[0].isMain && list.agents[0].color == nil && list.agents[0].browser == nil)
    let research = list.agents[1]
    #expect(research.name == "Research" && research.color == "teal" && research.homeSession == "h1")
    #expect(research.state == .waiting && research.needsUser && research.slot == 1 && research.browser == "up")
    #expect(AgentInfo.colors.count == 12)

    let card = try JSONDecoder().decode(
        PendingCard.self,
        from: Data(
            #"{"id":"c1","kind":"browser","task":"t1","session":"h1","agent":"a1","agent_name":"Research","created":1795996918,"summary":"writes on the page"}"#
                .utf8))
    #expect(card.agent == "a1" && card.agentName == "Research" && card.session == "h1" && card.kind == "browser")

    // A conversation says whose it is; an older agentd's is the main agent's.
    let theirs = try JSONDecoder().decode(AgentSession.self, from: Data(#"{"id":"h1","title":"Research","agent":"a1"}"#.utf8))
    let older = try JSONDecoder().decode(AgentSession.self, from: Data(#"{"id":"c1","title":"Trip"}"#.utf8))
    #expect(theirs.agent == "a1" && older.agent == "main")
}

@Test func aScopedClientAsksForThatAgentsAndTheMainAgentsAsBefore() async throws {
    let stub = StubAgentd()
    stub.on("GET /api/v1/sessions", #"{"sessions":[],"running_limit":3}"#)
    stub.on("GET /api/v1/schedules", #"{"schedules":[]}"#)
    stub.on("GET /api/v1/secrets", #"{"secrets":[]}"#)
    stub.on("GET /api/v1/memory", #"{"memories":[]}"#)
    stub.on("DELETE /api/v1/secrets/ACME_KEY", #"{"ok":true}"#)
    stub.on("POST /api/v1/sessions") { request in
        // The body says whose.
        let body = request.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        } ?? request.httpBody ?? Data()
        let agent = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["agent"] as? String ?? "main"
        return StubAgentd.Reply(status: 201, body: #"{"id":"n1","title":"","agent":"\#(agent)"}"#)
    }

    let research = stub.client.scoped(to: "a1")
    _ = try await research.sessions()
    _ = try await research.schedules()
    _ = try await research.secrets()
    _ = try await research.memories()
    try await research.deleteSecret(name: "ACME_KEY")
    #expect((try await research.createSession()).agent == "a1")
    #expect(
        stub.requests == [
            "GET /api/v1/sessions?agent=a1", "GET /api/v1/schedules?agent=a1", "GET /api/v1/secrets?agent=a1",
            "GET /api/v1/memory?agent=a1", "DELETE /api/v1/secrets/ACME_KEY?agent=a1", "POST /api/v1/sessions",
        ])

    // The main agent's: the requests an older desktop knows.
    let main = stub.client.scoped(to: "main")
    #expect(main.agent == nil)
    _ = try await main.sessions()
    _ = try await main.schedules()
    #expect((try await main.createSession()).agent == "main")
    #expect(stub.requests.suffix(3) == ["GET /api/v1/sessions", "GET /api/v1/schedules", "POST /api/v1/sessions"])
}

/// A desktop with the main agent and Research: each one's conversations by `agent=`.
private func desktopWithAgents() -> StubAgentd {
    let stub = StubAgentd()
    stub.on("GET /api/v1/status", statusBody)
    stub.on("GET /api/v1/agents", agentsBody)
    stub.on("GET /api/v1/sessions") { request in
        let agent = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "agent" }?.value
        return StubAgentd.Reply(
            body: agent == "a1"
                ? #"{"sessions":[{"id":"h1","title":"Research","agent":"a1"},{"id":"r2","title":"Pricing","agent":"a1"}],"running_limit":3}"#
                : #"{"sessions":[{"id":"main","title":"First","agent":"main"},{"id":"c1","title":"Trip","agent":"main"}],"running_limit":3}"#
        )
    }
    stub.on("GET /api/v1/sessions/r2", #"{"id":"r2","title":"Pricing","agent":"a1"}"#)
    stub.on("GET /api/v1/events/page", #"{"events":[],"more":false,"last_seq":40}"#)
    return stub
}

@MainActor
@Test func theConversationUsedLastShowsItsAgentAndSelectingAnotherSwitches() async throws {
    let key = "test.lastConversation.\(UUID())"
    UserDefaults.standard.set("r2", forKey: key)  // Research's, not its home
    defer { UserDefaults.standard.removeObject(forKey: key) }
    let stub = desktopWithAgents()
    stub.on("GET /api/v1/events") { _ in StubAgentd.Reply(body: "", stream: true) }

    let store = ChatStore(remembering: key)
    let run = Task { await store.run(client: stub.client) }
    defer { run.cancel() }
    try await waitUntil { store.agent == "a1" && store.sessions.map(\.id) == ["h1", "r2"] }
    #expect(store.agentsAvailable == true)
    #expect(store.currentAgent?.name == "Research")
    #expect(store.slots?.free == 4)

    // The switcher: the main agent's own conversation, and its list.
    store.select("main")
    #expect(store.agent == "main")
    try await waitUntil { store.sessions.map(\.id) == ["main", "c1"] }
    // An agent's home is known from the list of agents.
    store.show(agent: store.agents[1])
    #expect(store.selected == "h1" && store.agent == "a1")
    try await waitUntil { store.sessions.map(\.id) == ["h1", "r2"] }
}

@MainActor
@Test func theAgentOnScreenDeletedFallsBackToTheMainAgent() async throws {
    let stub = desktopWithAgents()
    stub.on("GET /api/v1/events") { _ in
        StubAgentd.Reply(body: sse([(41, "agent.deleted", #"{"agent":"a1","id":"a1","by":null}"#)]), stream: true)
    }
    let key = "test.lastConversation.\(UUID())"
    UserDefaults.standard.set("h1", forKey: key)
    defer { UserDefaults.standard.removeObject(forKey: key) }
    let store = ChatStore(remembering: key)
    let run = Task { await store.run(client: stub.client) }
    defer { run.cancel() }
    try await waitUntil { store.notice != nil }
    #expect(store.notice == "That agent was deleted.")
    #expect(store.agent == "main" && store.selected == "main")
    #expect(!store.agents.contains { $0.id == "a1" })
}

@MainActor
@Test func aDesktopFromBeforeAgentsIsTheMainAgentsAlone() async throws {
    let stub = StubAgentd()
    stub.on("GET /api/v1/status", statusBody)
    stub.on("GET /api/v1/sessions", #"{"sessions":[{"id":"main","title":"First"}],"running_limit":3}"#)
    stub.on("GET /api/v1/events/page", #"{"events":[],"more":false,"last_seq":1}"#)
    stub.on("GET /api/v1/events") { _ in StubAgentd.Reply(body: "", stream: true) }
    let store = ChatStore()
    let run = Task { await store.run(client: stub.client) }
    defer { run.cancel() }
    try await waitUntil { store.agentsAvailable == false && store.ready }
    #expect(store.agents.isEmpty && store.agent == "main")
    #expect(!stub.requests.contains { $0.contains("agent=") })
}
