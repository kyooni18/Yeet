import Foundation
import GenericAI

/// A prepared action: the host delivers `effect.command` to the backend, then commits (Rust `PreparedSettingsAction`).
public struct PreparedSettingsAction: Sendable {
    let state: SettingsState
    public let effect: SettingsEffect
}

/// Port of Yeet UI/settings_session.rs: per-application settings projection and delivery-safe interaction checkpoints.
/// `state` arguments are the Rust BridgeState JSON.
public struct SettingsSession: Sendable {
    public private(set) var state = SettingsState()
    public private(set) var environment = SettingsEnvironment()
    /// Rust `settings_revision`: increments on every published change.
    public private(set) var revision: UInt64 = 0
    /// The last published `SettingsView` JSON.
    public private(set) var currentView: JSON = .null

    public init() {}

    /// Rust `SettingsSession::new`: the initial view at revision 0.
    public init(state harness: JSON) {
        currentView = state.view(environment, harness: harness).json
    }

    /// Installs the host environment; returns the view when it changed.
    @discardableResult
    public mutating func configure(_ environment: SettingsEnvironment, state harness: JSON) -> JSON? {
        self.environment = environment
        state.reconcile(environment, harness: harness)
        return refresh(harness)
    }

    public func view(_ harness: JSON) -> JSON {
        var copy = state
        copy.reconcile(environment, harness: harness)
        return copy.view(environment, harness: harness).json
    }

    public func prepare(_ action: SettingsAction, state harness: JSON) -> PreparedSettingsAction {
        var next = state
        let effect = next.apply(action, env: environment, harness: harness)
        return PreparedSettingsAction(state: next, effect: effect)
    }

    /// The host must deliver `prepared.effect.command` before accepting this checkpoint.
    @discardableResult
    public mutating func commit(_ prepared: PreparedSettingsAction, state harness: JSON) -> (view: JSON, effect: SettingsEffect) {
        state = prepared.state
        publish(harness, force: true)
        return (currentView, prepared.effect)
    }

    /// Prepare and commit in one step. `effect` is the `SettingsUiEffect` JSON; `commands` holds the FrontendCommand
    /// (at most one) the host must execute. Unparseable actions change nothing.
    public mutating func apply(_ action: JSON, state harness: JSON) -> (view: JSON, effect: JSON?, commands: [JSON]) {
        guard let action = SettingsAction(json: action) else { return (currentView, JSON?.none, []) }
        let (view, effect) = commit(prepare(action, state: harness), state: harness)
        return (view, effect.ui, effect.command.map { [$0] } ?? [])
    }

    /// Republishes when the view changed; returns the new view or nil.
    public mutating func refresh(_ harness: JSON) -> JSON? {
        publish(harness, force: false) ? currentView : JSON?.none
    }

    @discardableResult
    private mutating func publish(_ harness: JSON, force: Bool) -> Bool {
        state.reconcile(environment, harness: harness)
        let view = state.view(environment, harness: harness).json
        if !force && view == currentView { return false }
        currentView = view
        if revision < .max { revision += 1 }
        return true
    }
}
