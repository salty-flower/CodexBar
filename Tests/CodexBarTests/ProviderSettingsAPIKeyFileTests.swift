import CodexBarCore
import SwiftUI
import Testing
@testable import CodexBar

@MainActor
struct ProviderSettingsAPIKeyFileTests {
    private static func fields() -> [ProviderSettingsFieldDescriptor] {
        [
            ProviderSettingsFieldDescriptor(
                id: "commandcode-api-key",
                title: "API key",
                subtitle: "Stored in the CodexBar config file. You can also set COMMAND_CODE_API_KEY.",
                kind: .secure,
                placeholder: "API key",
                binding: .constant(""),
                actions: [],
                isVisible: nil).editingProviderAPIKey(),
            ProviderSettingsFieldDescriptor(
                id: "commandcode-cookie",
                title: "",
                subtitle: "",
                kind: .secure,
                placeholder: "Cookie: …",
                binding: .constant(""),
                actions: [],
                isVisible: nil),
        ]
    }

    @Test
    func `configured key file replaces the API key editor with its path`() throws {
        let config = ProviderConfig(id: .commandcode, apiKeyFile: "/run/secrets/command-code")

        let fields = ProviderSettingsFieldDescriptor.applyingAPIKeyFile(
            Self.fields(),
            provider: .commandcode,
            config: config)

        let apiKey = try #require(fields.first { $0.id == "commandcode-api-key" })
        #expect(apiKey.kind == .readOnly)
        #expect(apiKey.binding.wrappedValue == "/run/secrets/command-code")
        #expect(apiKey.subtitle == ProviderSettingsFieldDescriptor.apiKeyFileSubtitle)
        #expect(fields.first { $0.id == "commandcode-cookie" }?.kind == .secure)
    }

    @Test
    func `inline key keeps the editable API key field`() {
        let fields = ProviderSettingsFieldDescriptor.applyingAPIKeyFile(
            Self.fields(),
            provider: .commandcode,
            config: ProviderConfig(id: .commandcode, apiKey: "inline-key"))
        #expect(fields.map(\.kind) == [.secure, .secure])
    }

    @Test
    func `providers that ignore apiKeyFile keep the editable field`() {
        let fields = ProviderSettingsFieldDescriptor.applyingAPIKeyFile(
            Self.fields(),
            provider: .moonshot,
            config: ProviderConfig(id: .moonshot, apiKeyFile: "/run/secrets/moonshot"))
        #expect(fields.map(\.kind) == [.secure, .secure])
    }
}
