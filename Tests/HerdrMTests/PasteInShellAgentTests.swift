import Foundation
import HerdrKit
import Testing
@testable import herdrm

/// Claude started inside a shell session: the pane was attached as a terminal,
/// but herdr now reports an agent in it, so pasting an image must follow that agent's policy.
@Suite(.serialized) @MainActor
struct PasteInShellAgentTests {
    private func model(agentKind: String?) throws -> (AppModel, Device) {
        let suite = "PasteInShellAgentTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = AppModel(attentionDefaults: defaults)
        let device = Device.local
        model.devices = [device]
        var state = DeviceSessionState()
        var json: [String: Any] = ["name": "Shell", "workspace_id": "ws-0", "tab_id": "tab-0", "pane_id": "pane-0"]
        if let agentKind { json["agent"] = agentKind }
        state.agents = agentKind == nil ? [] : [
            try JSONDecoder().decode(AgentInfo.self, from: JSONSerialization.data(withJSONObject: json))
        ]
        model.sessions[device.id] = state
        return (model, device)
    }

    @Test func aShellPaneRunningClaudeGetsClaudesAttachmentPolicy() throws {
        let (model, device) = try model(agentKind: "claude")

        let capabilities = model.attachmentCapabilities(deviceID: device.id, paneID: "pane-0")

        #expect(capabilities?.nativeClipboardImageData == true)
        #expect(model.liveAgentKind(deviceID: device.id, paneID: "pane-0") == "claude")
    }

    @Test func aShellPaneWithNoAgentHasNoPolicy() throws {
        let (model, device) = try model(agentKind: nil)

        #expect(model.attachmentCapabilities(deviceID: device.id, paneID: "pane-0") == nil)
        #expect(model.liveAgentKind(deviceID: device.id, paneID: "pane-0") == nil)
    }

    @Test func anotherPanesAgentDoesNotLeakIn() throws {
        let (model, device) = try model(agentKind: "claude")

        #expect(model.attachmentCapabilities(deviceID: device.id, paneID: "pane-9") == nil)
    }
}

/// An image on the clipboard and no policy for the pane: ⌘V used to paste the
/// clipboard's (empty) text and do nothing. A plain shell takes the file's path instead.
struct ImagePasteWithoutPolicyTests {
    @Test func aPlainShellTakesAnImageAsAShellQuotedPath() {
        for kind in [Device.Kind.local, .ssh(target: "u@h")] {
            #expect(AgentAttachmentDeliveryPolicy.imagePasteAction(
                capabilities: nil, deviceKind: kind, hasText: false
            ) == .devicePaths(.shellQuoted))
        }
    }

    @Test func anImageWithTextOnTheClipboardStillPastesTheText() {
        // A copied spreadsheet range carries a picture and its text.
        #expect(AgentAttachmentDeliveryPolicy.imagePasteAction(
            capabilities: nil, deviceKind: .local, hasText: true
        ) == .unsupported)
    }

    @Test func anAgentWithAPolicyKeepsIt() {
        let capabilities = AgentAttachmentCapabilities(nativeClipboardImageData: true, imagePath: .shellQuoted, filePath: .shellQuoted)
        #expect(AgentAttachmentDeliveryPolicy.imagePasteAction(
            capabilities: capabilities, deviceKind: .local, hasText: false
        ) == .nativeClipboard)
        #expect(AgentAttachmentDeliveryPolicy.imagePasteAction(
            capabilities: capabilities, deviceKind: .ssh(target: "u@h"), hasText: true
        ) == .devicePaths(.shellQuoted))
    }
}
