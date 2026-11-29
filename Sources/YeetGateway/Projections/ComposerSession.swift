import Foundation
import GenericAI

/// A prepared action: the host delivers `effect.command` to the backend, then commits (Rust `PreparedComposerAction`).
public struct PreparedComposerAction: Sendable {
    let state: ComposerState
    public let effect: ComposerEffect
}

/// Port of Yeet UI/composer_session.rs: per-application composer projection and delivery-safe interaction checkpoints.
/// `state` arguments are the Rust BridgeState JSON.
public struct ComposerSession: Sendable {
    public private(set) var state = ComposerState()
    public private(set) var environment = ComposerEnvironment()
    /// Rust `composer_revision`: increments on every published change.
    public private(set) var revision: UInt64 = 0
    /// The last published `ComposerView`.
    public private(set) var currentView: JSON = .null

    public init() {}

    /// Rust `ComposerSession::new`: the initial view at revision 0.
    public init(state harness: JSON) {
        currentView = state.view(environment, harness: harness)
    }

    /// Installs the host environment; returns the view when it changed.
    @discardableResult
    public mutating func configure(_ environment: ComposerEnvironment, state harness: JSON) -> JSON? {
        self.environment = environment
        state.reconcile(environment)
        return refresh(harness)
    }

    public func view(_ harness: JSON) -> JSON { state.view(environment, harness: harness) }

    public func prepare(_ action: ComposerAction, state harness: JSON) -> PreparedComposerAction {
        var next = state
        let effect = next.apply(action, env: environment, harness: harness)
        return PreparedComposerAction(state: next, effect: effect)
    }

    /// The host must deliver `prepared.effect.command` before accepting this checkpoint.
    @discardableResult
    public mutating func commit(_ prepared: PreparedComposerAction, state harness: JSON) -> (view: JSON, effect: ComposerEffect) {
        if prepared.state.editor.context == environment.context && prepared.state.editor.revision >= state.editor.revision {
            state = prepared.state
        }
        publish(harness, force: true)
        return (currentView, prepared.effect)
    }

    /// Prepare and commit in one step. `effect` is the `ComposerUiEffect` JSON; `commands` holds the FrontendCommand
    /// (at most one) the host must execute. Unparseable actions change nothing.
    public mutating func apply(_ action: JSON, state harness: JSON) -> (view: JSON, effect: JSON?, commands: [JSON]) {
        guard let action = ComposerAction(json: action) else { return (currentView, JSON?.none, []) }
        let (view, effect) = commit(prepare(action, state: harness), state: harness)
        return (view, effect.ui, effect.command.map { [$0] } ?? [])
    }

    /// Republishes when the view changed; returns the new view or nil.
    public mutating func refresh(_ harness: JSON) -> JSON? {
        publish(harness, force: false) ? currentView : JSON?.none
    }

    @discardableResult
    private mutating func publish(_ harness: JSON, force: Bool) -> Bool {
        let view = state.view(environment, harness: harness)
        if !force && view == currentView { return false }
        currentView = view
        if revision < .max { revision += 1 }
        return true
    }
}
