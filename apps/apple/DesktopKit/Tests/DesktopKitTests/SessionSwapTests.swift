import Foundation
import Synchronization
import Testing

@testable import AgentAPI

/// The session a client asks for, replaced as the tailnet replaces its own.
private final class Swappable: Sendable {
    private let current = Mutex(StubAgentd.makeSession())

    var session: URLSession { current.withLock { $0 } }

    /// A new session in its place; returns the old one.
    func replace() -> URLSession {
        current.withLock { session in
            defer { session = StubAgentd.makeSession() }
            return session
        }
    }
}

/// A client kept across a reconnect (by the chat store, by a task) uses the new
/// session: starting a request on the replaced one, which is invalidated,
/// raises an Objective-C exception that ends the app (the Mac app after a
/// sleep, the iPhone app after a suspension).
@Test func clientKeptAcrossAReconnectUsesTheNewSession() async throws {
    let stub = StubAgentd()
    stub.on("GET /api/v1/sessions", #"{"sessions":[],"running_limit":3}"#)
    let sessions = Swappable()
    let client = AgentClient(baseURL: URL(string: "http://\(stub.host)")!, currentSession: { sessions.session })

    _ = try await client.sessions()
    sessions.replace().invalidateAndCancel()
    // A copy made before the reconnect too (the store scopes it per agent).
    _ = try await client.scoped(to: "a1").sessions()

    #expect(stub.count("GET /api/v1/sessions") == 2)
}
