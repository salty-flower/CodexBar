import Foundation
import Testing
@testable import CodexBarCLI
@testable import CodexBarCore

struct ProviderAPIKeyFileTests {
    private final class KeyRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [String] = []

        func append(_ key: String) {
            self.lock.withLock { self.keys.append(key) }
        }

        func snapshot() -> [String] {
            self.lock.withLock { self.keys }
        }
    }

    private static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexbar-api-key-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func writeKey(_ contents: String, in directory: URL, name: String = "key") throws -> String {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url.path
    }

    private static func environment(
        provider: UsageProvider,
        config: ProviderConfig,
        base: [String: String] = [:]) -> [String: String]
    {
        ProviderEnvironmentResolver.resolve(base: base, provider: provider, config: config, selectedAccount: nil)
    }

    private static func context(
        sourceMode: ProviderSourceMode,
        env: [String: String]) -> ProviderFetchContext
    {
        let detection = BrowserDetection(cacheTTL: 0)
        return ProviderFetchContext(
            runtime: .cli,
            sourceMode: sourceMode,
            includeCredits: true,
            webTimeout: 1,
            webDebugDumpHTML: false,
            verbose: false,
            env: env,
            settings: nil,
            fetcher: UsageFetcher(),
            claudeFetcher: ClaudeUsageFetcher(browserDetection: detection),
            browserDetection: detection)
    }

    // MARK: - Config coding

    @Test
    func `apiKeyFile round-trips through config encoding without an inline key`() throws {
        let json = Data("""
        {"version":1,"providers":[{"id":"commandcode","apiKeyFile":"/run/secrets/command-code","enabled":true}]}
        """.utf8)
        let config = try CodexBarConfig.decode(from: json)
        let provider = try #require(config.providerConfig(for: .commandcode))
        #expect(provider.apiKeyFile == "/run/secrets/command-code")
        #expect(provider.apiKey == nil)

        let reencoded = try CodexBarConfig.decode(from: config.normalized().encodedData())
        let roundTripped = try #require(reencoded.providerConfig(for: .commandcode))
        #expect(roundTripped.apiKeyFile == "/run/secrets/command-code")
        #expect(roundTripped.apiKey == nil)
        #expect(roundTripped.extensionValues["apiKeyFile"] == nil)
    }

    @Test
    func `config dump keeps the path visible because it is not a secret`() {
        let config = ProviderConfig(id: .opencodego, apiKeyFile: "/run/secrets/opencode")
        #expect(config.sanitizedForDump().apiKeyFile == "/run/secrets/opencode")
    }

    @Test
    func `iCloud sync neither uploads nor applies an inline key beside a key file`() throws {
        let local = ProviderConfig(id: .commandcode, apiKeyFile: "/run/secrets/command-code")
        let fields = try ProviderIntentPayload.secretFields(
            for: local,
            includeSecrets: true,
            previouslyUploadedFields: [ProviderIntentSecretField.apiKey.rawValue])
        #expect(fields[ProviderIntentSecretField.apiKey.rawValue] == nil)

        let applied = try ProviderIntentPayload(config: local).applying(
            to: local,
            secretFields: [ProviderIntentSecretField.apiKey.rawValue: "remote-inline-key"],
            canEnable: { _, _ in true })
        #expect(applied.apiKey == nil)
        #expect(applied.apiKeyFile == "/run/secrets/command-code")
    }

    // MARK: - Resolution

    @Test
    func `key file reaches the Command Code request environment and selects the API source`() async throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("command-file-key\n", in: directory)
        let config = ProviderConfig(id: .commandcode, apiKeyFile: path)

        let env = Self.environment(provider: .commandcode, config: config)

        #expect(env[CommandCodeSettingsReader.apiKeyEnvironmentKey] == "command-file-key")
        #expect(ProviderAPIKeyFile.failure(in: env) == nil)
        let strategies = await CommandCodeProviderDescriptor.descriptor.fetchPlan.pipeline
            .resolveStrategies(Self.context(sourceMode: .auto, env: env))
        #expect(strategies.map(\.id) == ["commandcode.api"])
    }

    @Test
    func `key file reaches the OpenCode Go API request`() async throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("  opencode-file-key  \n", in: directory)
        let env = Self.environment(
            provider: .opencodego,
            config: ProviderConfig(id: .opencodego, apiKeyFile: path))
        #expect(env[OpenCodeGoSettingsReader.apiKeyEnvironmentKey] == "opencode-file-key")

        let recorder = KeyRecorder()
        let strategy = OpenCodeGoAPIUsageFetchStrategy(
            cliCredentialLoader: { _ in nil },
            usageFetcher: { _, key in
                recorder.append(key)
                throw URLError(.notConnectedToInternet)
            })
        await #expect(throws: URLError.self) {
            _ = try await strategy.fetch(Self.context(sourceMode: .api, env: env))
        }
        #expect(recorder.snapshot() == ["opencode-file-key"])
    }

    @Test
    func `surrounding whitespace and newlines are trimmed from the file`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("\n\t  sk-file-key \r\n\n", in: directory)
        #expect(try ProviderAPIKeyFile.read(path: path).get() == "sk-file-key")
    }

    @Test
    func `a rotated file is read again on the next resolution`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("first-key", in: directory)
        let config = ProviderConfig(id: .commandcode, apiKeyFile: path)

        let first = Self.environment(provider: .commandcode, config: config)
        _ = try Self.writeKey("second-key\n", in: directory)
        let second = Self.environment(provider: .commandcode, config: config)

        #expect(first[CommandCodeSettingsReader.apiKeyEnvironmentKey] == "first-key")
        #expect(second[CommandCodeSettingsReader.apiKeyEnvironmentKey] == "second-key")
    }

    @Test
    func `key file replaces an inherited environment key like an inline config key`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("file-key", in: directory)
        let env = Self.environment(
            provider: .commandcode,
            config: ProviderConfig(id: .commandcode, apiKeyFile: path),
            base: [CommandCodeSettingsReader.apiKeyEnvironmentKey: "environment-key"])
        #expect(env[CommandCodeSettingsReader.apiKeyEnvironmentKey] == "file-key")
    }

    @Test
    func `missing file is reported without falling through to other sources`() async throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("absent").path
        let env = Self.environment(
            provider: .commandcode,
            config: ProviderConfig(id: .commandcode, apiKeyFile: path),
            base: [CommandCodeSettingsReader.apiKeyEnvironmentKey: "environment-key"])

        #expect(env[CommandCodeSettingsReader.apiKeyEnvironmentKey] == nil)
        #expect(ProviderAPIKeyFile.failure(in: env) == .init(reason: .missing, path: path))

        let outcome = await CommandCodeProviderDescriptor.descriptor.fetchPlan
            .fetchOutcome(context: Self.context(sourceMode: .auto, env: env), provider: .commandcode)
        #expect(outcome.attempts.isEmpty)
        guard case let .failure(error) = outcome.result else {
            Issue.record("Expected an API key file failure")
            return
        }
        let classified = try #require(error as? ProviderFetchClassifiedError)
        #expect(classified.kind == .missingCredential)
        #expect(classified.message == "Command Code API key file \(path) is not usable: the file does not exist.")
    }

    @Test
    func `empty file is reported as empty`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey(" \n\n", in: directory)
        #expect(ProviderAPIKeyFile.read(path: path) == .failure(.init(reason: .empty, path: path)))
    }

    @Test
    func `only auto and api sources stop at an unusable key file`() async {
        struct StubStrategy: ProviderFetchStrategy {
            let id = "stub.web"
            let kind: ProviderFetchKind = .web
            func isAvailable(_: ProviderFetchContext) async -> Bool {
                true
            }

            func fetch(_: ProviderFetchContext) async throws -> ProviderFetchResult {
                self.makeResult(
                    usage: UsageSnapshot(primary: nil, secondary: nil, updatedAt: Date()),
                    sourceLabel: "stub")
            }

            func shouldFallback(on _: Error, context _: ProviderFetchContext) -> Bool {
                false
            }
        }
        let pipeline = ProviderFetchPipeline(resolveStrategies: { _ in [StubStrategy()] })
        let env = Self.environment(
            provider: .commandcode,
            config: ProviderConfig(id: .commandcode, apiKeyFile: "/nonexistent/codexbar-key"))

        for mode in [ProviderSourceMode.web, .cli, .oauth] {
            let outcome = await pipeline.fetch(
                context: Self.context(sourceMode: mode, env: env),
                provider: .commandcode)
            #expect(outcome.attempts.map(\.strategyID) == ["stub.web"])
        }
        for mode in [ProviderSourceMode.auto, .api] {
            let outcome = await pipeline.fetch(
                context: Self.context(sourceMode: mode, env: env),
                provider: .commandcode)
            #expect(outcome.attempts.isEmpty)
        }
    }

    @Test
    func `inline key and key file together fail instead of picking one`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("file-key", in: directory)
        let env = Self.environment(
            provider: .commandcode,
            config: ProviderConfig(id: .commandcode, apiKey: "inline-key", apiKeyFile: path))
        #expect(env[CommandCodeSettingsReader.apiKeyEnvironmentKey] == nil)
        #expect(ProviderAPIKeyFile.failure(in: env)?.reason == .conflictsWithAPIKey)
    }

    @Test
    func `selected token account does not consult the provider key file`() {
        let account = ProviderTokenAccount(
            id: UUID(),
            label: "Account",
            token: "account-key",
            addedAt: 0,
            lastUsed: nil)
        let env = ProviderEnvironmentResolver.resolve(
            base: [:],
            provider: .opencodego,
            config: ProviderConfig(id: .opencodego, apiKeyFile: "/nonexistent/codexbar-key"),
            selectedAccount: account)
        #expect(ProviderAPIKeyFile.failure(in: env) == nil)
        #expect(env[OpenCodeGoSettingsReader.apiKeyEnvironmentKey] == "account-key")
    }

    // MARK: - Validation

    @Test
    func `config validation reports both keys set and relative paths`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("file-key", in: directory)
        var config = CodexBarConfig.makeDefault()
        config.setProviderConfig(ProviderConfig(id: .commandcode, apiKey: "inline-key", apiKeyFile: path))
        config.setProviderConfig(ProviderConfig(id: .opencodego, apiKeyFile: "secrets/opencode"))
        config.setProviderConfig(ProviderConfig(id: .moonshot, apiKeyFile: path))

        let issues = CodexBarConfigValidator.validate(config).filter { $0.field == "apiKeyFile" }

        #expect(issues.contains { $0.provider == .commandcode && $0.code == "api_key_file_conflict" && $0
                .severity == .error
        })
        #expect(issues.contains { $0.provider == .opencodego && $0.code == "api_key_file_relative" && $0
                .severity == .error
        })
        #expect(issues.contains { $0.provider == .moonshot && $0.code == "api_key_file_unsupported" })
    }

    @Test
    func `config validation warns about an unreadable file and accepts it as an API credential`() throws {
        let path = "/nonexistent/codexbar-key"
        var config = CodexBarConfig.makeDefault()
        config.setProviderConfig(ProviderConfig(id: .commandcode, source: .api, apiKeyFile: path))

        let issues = CodexBarConfigValidator.validate(config).filter { $0.provider == .commandcode }

        let unreadable = try #require(issues.first { $0.code == "api_key_file_unreadable" })
        #expect(unreadable.severity == .warning)
        #expect(unreadable.message == "apiKeyFile \(path) is not usable: the file does not exist.")
        #expect(!issues.contains { $0.code == "api_key_missing" })
    }

    @Test
    func `relative paths are rejected and home paths expand`() {
        #expect(ProviderAPIKeyFile.absolutePath("secrets/key") == nil)
        #expect(ProviderAPIKeyFile.read(path: "secrets/key") == .failure(.init(
            reason: .relativePath,
            path: "secrets/key")))
        #expect(ProviderAPIKeyFile.absolutePath("~/secrets/key")?.hasPrefix("/") == true)
    }

    // MARK: - CLI

    @Test
    func `set api key file stores only the path and replaces an inline key`() throws {
        var config = CodexBarConfig.makeDefault()
        config.setProviderConfig(ProviderConfig(id: .commandcode, apiKey: "inline-key"))

        let updated = CodexBarCLI.configSettingAPIKeyFile(
            config,
            provider: .commandcode,
            path: "/run/secrets/command-code",
            enableProvider: true)

        let provider = try #require(updated.providerConfig(for: .commandcode))
        #expect(provider.apiKeyFile == "/run/secrets/command-code")
        #expect(provider.apiKey == nil)
        #expect(provider.enabled == true)

        let inline = CodexBarCLI.configSettingAPIKey(
            updated,
            provider: .commandcode,
            apiKey: "new-inline-key",
            enableProvider: false)
        #expect(inline.providerConfig(for: .commandcode)?.apiKeyFile == nil)
        #expect(inline.providerConfig(for: .commandcode)?.apiKey == "new-inline-key")
    }

    @Test
    func `set api key file input rejects relative paths, mixed inputs, and unsupported providers`() throws {
        #expect(try CodexBarCLI.resolveConfigAPIKeyInput(
            provider: .opencodego,
            apiKey: nil,
            filePath: "/run/secrets/opencode",
            readFromStdin: false) == .file("/run/secrets/opencode"))
        #expect(throws: CLIArgumentError.self) {
            try CodexBarCLI.resolveConfigAPIKeyInput(
                provider: .opencodego, apiKey: nil, filePath: "secrets/opencode", readFromStdin: false)
        }
        #expect(throws: CLIArgumentError.self) {
            try CodexBarCLI.resolveConfigAPIKeyInput(
                provider: .opencodego, apiKey: "inline", filePath: "/run/secrets/opencode", readFromStdin: false)
        }
        #expect(throws: CLIArgumentError.self) {
            try CodexBarCLI.resolveConfigAPIKeyInput(
                provider: .moonshot, apiKey: nil, filePath: "/run/secrets/moonshot", readFromStdin: false)
        }
    }

    @Test
    func `clear credential with api key flag also clears the key file path`() {
        var config = CodexBarConfig.makeDefault()
        config.setProviderConfig(ProviderConfig(id: .opencodego, apiKeyFile: "/run/secrets/opencode"))

        let (updated, cleared) = CodexBarCLI.configClearingCredential(
            config,
            provider: .opencodego,
            fields: CodexBarCLI.configCredentialFields(apiKey: true, cookie: false))

        #expect(cleared == [.apiKeyFile])
        #expect(updated.providerConfig(for: .opencodego)?.apiKeyFile == nil)
    }

    @Test
    func `diagnostic auth summary reports the key file mode without the key`() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try Self.writeKey("secret-file-key", in: directory)
        let config = ProviderConfig(id: .commandcode, apiKeyFile: path)

        let summary = CodexBarCLI._diagnosticAuthSummaryForTesting(
            provider: .commandcode,
            account: nil,
            config: config,
            environment: Self.environment(provider: .commandcode, config: config),
            settings: nil)

        #expect(summary.configured)
        #expect(summary.modes.contains("apiKeyFile"))
        let encoded = try #require(try String(bytes: JSONEncoder().encode(summary), encoding: .utf8))
        #expect(!encoded.contains("secret-file-key"))
    }
}
