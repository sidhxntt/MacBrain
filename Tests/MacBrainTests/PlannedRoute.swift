@testable import MacBrain

/// Which way `LocalQueryPlanner`, the planner the app uses, sends a
/// question. The barrages assert this, so a wording that starts to route
/// differently fails there and not only in the answers.
enum PlannedRoute: String, Sendable {
    case casual
    case restricted
    /// Answered from this Mac's live state.
    case liveMac
    /// Limited to the connectors the question names, as a search or a typed
    /// operation.
    case namedSource
    /// An evidence search over every source. The planner does not separate
    /// general knowledge from personal questions; the relevance gate and the
    /// intent check do, after the search.
    case openSearch

    init(_ plan: LocalQueryPlan) {
        switch plan {
        case .casual: self = .casual
        case .restricted: self = .restricted
        case .system: self = .liveMac
        case .connectorCapability, .connector: self = .namedSource
        case .evidenceSearch(let scope): self = scope == nil ? .openSearch : .namedSource
        }
    }

    init(prompt: String, conversation: [ChatMessage] = []) {
        self.init(LocalQueryPlanner().plan(prompt: prompt, records: [], conversation: conversation))
    }
}
