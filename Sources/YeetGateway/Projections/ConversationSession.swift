import Foundation
import GenericAI

// Port of UI/conversation/state.rs and UI/conversation_session.rs.

/// Stable disclosure and work-selection state independent of native row geometry (one per client session).
public struct ConversationState: Equatable, Sendable {
    public var selected: String?
    public var expanded: [String: Bool] = [:]
    public var expandAll = false
    /// Native TUI shows every operation as an individual, independently expandable row. Web/Remote retains compact
    /// multi-call groups by default.
    public var individualWorkRows = false
    /// Inspect-work opens running tools by default.
    public var inspectWork = false
    private var attention: [String: Bool] = [:]

    public init() {}

    public static func inspectWork() -> ConversationState {
        var state = ConversationState()
        state.inspectWork = true
        return state
    }

    func expandedFor(_ id: String, default value: Bool) -> Bool {
        expandAll || (expanded[id] ?? value)
    }

    func view(_ harness: ConversationHarness) -> ConversationView {
        conversationProject(harness.conversation, harness, self)
    }

    /// Reconcile attention transitions and stable IDs before publishing a view.
    mutating func project(_ harness: ConversationHarness) -> ConversationView {
        let view = self.view(harness)
        let ids = view.workIds
        if let selected, !ids.contains(selected) { self.selected = nil }
        for item in view.items {
            if case .activity(let id, let group) = item {
                let attention = group.awaitsPermission
                if attention && self.attention[id] == false { expanded[id] = true }
                self.attention[id] = attention
            }
        }
        return self.view(harness)
    }

    mutating func apply(_ action: ConversationAction, view: ConversationView,
                        harness: ConversationHarness) -> ConversationEffect {
        var effect = ConversationEffect()
        switch action {
        case .toggle(let id):
            if let current = Self.disclosureExpanded(view, id) { expanded[id] = !current }
        case .select(let id):
            selected = id.flatMap { view.workIds.contains($0) ? $0 : nil }
        case .moveSelection(let delta):
            let ids = view.workIds
            if ids.isEmpty {
                selected = nil
            } else {
                let target: Int
                if let selected, let current = ids.firstIndex(of: selected) {
                    target = min(max(current + delta, 0), ids.count - 1)
                } else {
                    target = delta < 0 ? ids.count - 1 : 0
                }
                selected = ids[target]
            }
        case .setExpandAll(let value): expandAll = value
        case .setInspectWork(let value): inspectWork = value
        case .copy(let id), .edit(let id), .regenerate(let id):
            let entry = view.items.lazy.compactMap { item -> ConversationEntry? in
                if case .entry(_, let entry, _, _) = item, entry.id == id { return entry }
                return nil
            }.first
            guard let entry else { break }
            switch (entry.kind, action) {
            case (.user(let content), .copy), (.assistant(let content, _), .copy):
                effect.copy = (entry.id, content)
            case (.user(let content), .edit) where !harness.isStreaming && view.lastUserId == entry.id:
                effect.editDraft = content
            case (.assistant, .regenerate) where !harness.isStreaming && view.lastAssistantId == entry.id:
                effect.regenerateLast = true
            default: break
            }
        case .reset:
            let inspect = inspectWork
            let individual = individualWorkRows
            self = ConversationState()
            inspectWork = inspect
            individualWorkRows = individual
        }
        return effect
    }

    private static func disclosureExpanded(_ view: ConversationView, _ id: String) -> Bool? {
        if id.hasPrefix("raw:") {
            let key = String(id.dropFirst(4))
            for item in view.items {
                if case .activity(_, let group) = item, let event = group.events.first(where: { $0.key == key }) {
                    return event.trace.rawExpanded
                }
            }
            return nil
        }
        for item in view.items {
            switch item {
            case .entry(let entryId, _, _, let prompt?) where entryId == id:
                return prompt.expanded
            case .activity(let groupId, let group):
                if groupId == id { return group.expanded }
                if let event = group.events.first(where: { $0.key == id && $0.trace.revealsDetails }) {
                    return event.trace.expanded
                }
            default: break
            }
        }
        return nil
    }
}

/// `ConversationProjection`: what a `ui_conversation` message carries.
public struct ConversationProjection: Equatable, Sendable {
    public var conversationRevision: UInt64
    /// The message's `view`.
    public var view: JSON
}

/// An action whose effect is known but whose state change is not yet published (see `ConversationSession.prepare`).
public struct PreparedConversationAction: Sendable {
    fileprivate var state: ConversationState
    public var effect: ConversationEffect
}

/// Shared transcript intent and delivery-safe command checkpoints (UI/conversation_session.rs). The input everywhere is
/// the Rust `BridgeState` JSON.
public struct ConversationSession: Sendable {
    public private(set) var state: ConversationState
    private var projectionValue: ConversationProjection

    public init(_ harnessState: JSON, individualWorkRows: Bool = false) {
        var state = ConversationState()
        state.individualWorkRows = individualWorkRows
        let view = state.project(ConversationHarness(harnessState))
        self.state = state
        projectionValue = ConversationProjection(conversationRevision: 0, view: view.json)
    }

    /// An empty session (no conversation yet).
    public init() { self.init(.object([:])) }

    /// Changes whenever the shared conversation projection changes.
    public var revision: UInt64 { projectionValue.conversationRevision }

    public var projection: ConversationProjection { projectionValue }

    /// The `view` this session's state gives for a harness state, without publishing it.
    public func view(_ harnessState: JSON) -> JSON {
        var state = self.state
        return state.project(ConversationHarness(harnessState)).json
    }

    /// Computes an action's effect. When `effect.regenerateLast` is set, the host delivers that command first and
    /// calls `commit` only once it was accepted.
    public func prepare(_ action: ConversationAction, state harnessState: JSON) -> PreparedConversationAction {
        let harness = ConversationHarness(harnessState)
        var state = self.state
        let view = state.project(harness)
        let effect = state.apply(action, view: view, harness: harness)
        return PreparedConversationAction(state: state, effect: effect)
    }

    /// Publishes the prepared intent; always bumps the revision.
    public mutating func commit(_ prepared: PreparedConversationAction, state harnessState: JSON)
        -> (projection: ConversationProjection, effect: ConversationEffect) {
        state = prepared.state
        publish(ConversationHarness(harnessState), force: true)
        return (projectionValue, prepared.effect)
    }

    /// `ui_conversation_action` in one step: prepare and commit. Nil when `action` is not a conversation action. The
    /// returned effect's `uiJSON` is the message's `effect`; `regenerateLast` must still be delivered by the host.
    public mutating func apply(_ action: JSON, state harnessState: JSON)
        -> (projection: ConversationProjection, effect: ConversationEffect)? {
        guard let action = ConversationAction(json: action) else { return nil }
        return commit(prepare(action, state: harnessState), state: harnessState)
    }

    /// Re-projects after a harness state change; returns the new projection only when the view changed.
    @discardableResult
    public mutating func refresh(_ harnessState: JSON) -> ConversationProjection? {
        publish(ConversationHarness(harnessState), force: false) ? projectionValue : nil
    }

    private mutating func publish(_ harness: ConversationHarness, force: Bool) -> Bool {
        let view = state.project(harness).json
        if !force && view == projectionValue.view { return false }
        if projectionValue.conversationRevision < .max { projectionValue.conversationRevision += 1 }
        projectionValue.view = view
        return true
    }
}
