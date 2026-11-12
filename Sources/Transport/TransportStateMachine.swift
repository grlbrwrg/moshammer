/// The allowed ``TransportState`` transitions. Pure, so that it can be tested without a network.
///
/// ```
/// idle ─▶ connecting ─▶ authenticating ─▶ connected ─▶ disconnected
///   │          │               │
///   │          └───────────────┴─▶ failed
///   └─▶ disconnected(closedByUser)
/// ```
/// `disconnected` and `failed` are final.
struct TransportStateMachine: Sendable {
    private(set) var state: TransportState = .idle

    /// Moves to `next` if that is allowed. Returns whether the state changed.
    mutating func transition(to next: TransportState) -> Bool {
        guard Self.isAllowed(from: self.state, to: next) else { return false }
        self.state = next
        return true
    }

    static func isAllowed(from: TransportState, to: TransportState) -> Bool {
        switch (from, to) {
        case (.idle, .connecting),
            (.idle, .disconnected(.closedByUser)),
            (.connecting, .authenticating),
            (.connecting, .failed),
            (.authenticating, .connected),
            (.authenticating, .failed),
            (.connected, .disconnected):
            return true
        default:
            return false
        }
    }
}
