import Foundation
import GenericAI
import Testing
@testable import YeetGateway

struct SettingsProjectionTests {
    @Test func matchesRustFixtures() throws {
        let fixtures = try RustFixture.all("ui_settings")
        #expect(!fixtures.isEmpty)
        for fixture in fixtures {
            var session = SettingsSession()
            session.configure(.remoteHost, state: fixture.state)
            let difference = firstJSONDifference(session.view(fixture.state), try #require(fixture.message["view"]))
            #expect(difference == nil, "\(difference ?? "")")
        }
    }

    @Test func flexToggleAndBusyGuards() {
        var harness: JSON = ["active_model": "mock/x", "openai_flex": false, "settings_working": false,
                             "runtime_settings": ["appearance": "auto"]]
        let env = SettingsEnvironment()
        var state = SettingsState()
        #expect(state.view(env, harness: harness).controls.first { $0.id == "openai_flex" }?.enabled == false)
        harness["active_model"] = "openai/gpt"
        harness["auth_providers"] = [["provider": "openai", "authenticated": true, "method": "api-key"]]
        #expect(state.apply(.setToggle(id: "openai_flex", enabled: true), env: env, harness: harness).command
            == ["type": "set_open_ai_flex", "enabled": true])
        #expect(state.apply(.setChoice(id: "appearance", value: "dark"), env: env, harness: harness).command
            == ["type": "set_appearance", "appearance": "dark"])
        harness["settings_working"] = true
        #expect(state.view(env, harness: harness).controls.allSatisfy { !$0.enabled })
        #expect(state.apply(.setChoice(id: "appearance", value: "dark"), env: env, harness: harness).command == JSON?.none)
    }

    @Test func capabilityTogglesAndProviderNavigation() {
        let harness: JSON = [
            "available_capabilities": [["id": "skill:x", "kind": "skill", "name": "X", "description": "", "enabled": true]],
            "auth_providers": [["provider": "antigravity", "authenticated": false, "method": "none"]],
        ]
        let env = SettingsEnvironment()
        var state = SettingsState()
        let view = state.view(env, harness: harness)
        #expect(view.sections.contains { $0.id == "skills" })
        let provider = view.controls.first { $0.id == "provider:antigravity" }
        #expect(provider?.label == "Google Antigravity" && provider?.actionLabel == "Log in")
        #expect(state.apply(.activate("provider:antigravity"), env: env, harness: harness).command
            == ["type": "auth_login", "provider": "antigravity"])
        #expect(state.apply(.setToggle(id: "capability:skill:x", enabled: true), env: env, harness: harness).command == JSON?.none)
        #expect(state.apply(.setToggle(id: "capability:skill:x", enabled: false), env: env, harness: harness).command
            == ["type": "toggle_capability", "id": "skill:x"])
    }

    @Test func editorDeliveryKeepsFailedValues() {
        let harness: JSON = ["runtime_settings": ["appearance": "auto"]]
        var session = SettingsSession()
        session.configure(SettingsEnvironment(supportedEditors: [.contextLength]), state: harness)
        session.commit(session.prepare(.activate("context_length"), state: harness), state: harness)
        #expect(session.currentView["selected"] == "context_length")
        #expect(session.prepare(.submitEditor("128k"), state: harness).effect.command
            == ["type": "set_context_length", "length": 128000])
        let invalid = session.prepare(.submitEditor("invalid"), state: harness)
        #expect(invalid.effect.command == JSON?.none)
        session.commit(invalid, state: harness)
        #expect(session.currentView["editor"] != .null)
        #expect(session.currentView["notice"]?.string?.hasPrefix("Invalid context length") == true)
        let (view, effect) = session.commit(session.prepare(.submitEditor("auto"), state: harness), state: harness)
        #expect(effect.command == ["type": "set_context_length", "length": nil])
        #expect(view["editor"] == .null)
        #expect(session.refresh(harness) == JSON?.none)
    }
}
