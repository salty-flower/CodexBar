import Foundation

/// Reads a provider API key from the file named by a provider config's `apiKeyFile`.
///
/// The file is read on every resolution, so a rotated secret is picked up by the next fetch.
/// Only the path and a fixed reason ever reach errors, logs, or the projected environment.
public enum ProviderAPIKeyFile {
    /// Upper bound for a key file. Larger files are rejected instead of being read into memory.
    public static let maximumByteCount = 64 * 1024

    /// Projected in place of the key when the configured file cannot supply one.
    /// The value is `<reason>:<path>` and never contains key material.
    public static let failureEnvironmentKey = "CODEXBAR_API_KEY_FILE_FAILURE"

    public enum FailureReason: String, Sendable, Equatable, CaseIterable {
        case relativePath = "relative-path"
        case conflictsWithAPIKey = "conflicts-with-api-key"
        case missing
        case unreadable
        case empty
        case tooLarge = "too-large"

        public var explanation: String {
            switch self {
            case .relativePath: "the path must be absolute (or start with ~/)"
            case .conflictsWithAPIKey: "apiKey is also set; keep only one of apiKey and apiKeyFile"
            case .missing: "the file does not exist"
            case .unreadable: "the file is not readable"
            case .empty: "the file is empty"
            case .tooLarge: "the file is larger than \(ProviderAPIKeyFile.maximumByteCount / 1024) KiB"
            }
        }
    }

    public struct Failure: Error, Sendable, Equatable {
        public let reason: FailureReason
        public let path: String

        public init(reason: FailureReason, path: String) {
            self.reason = reason
            self.path = path
        }

        var environmentValue: String {
            "\(self.reason.rawValue):\(self.path)"
        }

        init?(environmentValue: String) {
            guard let separator = environmentValue.firstIndex(of: ":"),
                  let reason = FailureReason(rawValue: String(environmentValue[..<separator]))
            else { return nil }
            self.init(reason: reason, path: String(environmentValue[environmentValue.index(after: separator)...]))
        }
    }

    /// Expands a leading `~/` and returns nil for relative paths.
    public static func absolutePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = trimmed.hasPrefix("~/") ? (trimmed as NSString).expandingTildeInPath : trimmed
        return expanded.hasPrefix("/") ? expanded : nil
    }

    /// Reads and trims the key. Surrounding whitespace and newlines are removed; the key itself is never logged.
    public static func read(
        path raw: String,
        fileManager: FileManager = .default) -> Result<String, Failure>
    {
        let displayPath = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let path = self.absolutePath(raw) else {
            return .failure(Failure(reason: .relativePath, path: displayPath))
        }
        guard fileManager.fileExists(atPath: path) else {
            return .failure(Failure(reason: .missing, path: displayPath))
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return .failure(Failure(reason: .unreadable, path: displayPath))
        }
        defer { try? handle.close() }
        let data: Data
        do {
            data = try handle.read(upToCount: self.maximumByteCount + 1) ?? Data()
        } catch {
            return .failure(Failure(reason: .unreadable, path: displayPath))
        }
        guard data.count <= self.maximumByteCount else {
            return .failure(Failure(reason: .tooLarge, path: displayPath))
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(Failure(reason: .unreadable, path: displayPath))
        }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return .failure(Failure(reason: .empty, path: displayPath))
        }
        return .success(key)
    }

    /// Resolves the provider-level key from config: the inline `apiKey`, the `apiKeyFile` contents, or nil.
    /// Setting both is a conflict rather than a silent preference for either.
    public static func resolve(config: ProviderConfig) -> Result<String, Failure>? {
        guard let path = config.sanitizedAPIKeyFile else {
            return config.sanitizedAPIKey.map { .success($0) }
        }
        if config.sanitizedAPIKey != nil {
            return .failure(Failure(reason: .conflictsWithAPIKey, path: path))
        }
        return self.read(path: path)
    }

    /// The failure recorded by config projection for this fetch, if any.
    public static func failure(in environment: [String: String]) -> Failure? {
        environment[self.failureEnvironmentKey].flatMap(Failure.init(environmentValue:))
    }

    static func record(_ failure: Failure, in environment: inout [String: String]) {
        environment[self.failureEnvironmentKey] = failure.environmentValue
    }

    /// The error surfaced instead of falling through to another credential source.
    public static func fetchError(_ failure: Failure, provider: UsageProvider) -> ProviderFetchClassifiedError {
        let name = ProviderDescriptorRegistry.descriptor(for: provider).metadata.displayName
        return ProviderFetchClassifiedError(
            kind: .missingCredential,
            message: "\(name) API key file \(failure.path) is not usable: \(failure.reason.explanation).")
    }
}

extension ProviderConfig {
    /// The provider-level key from `apiKey` or `apiKeyFile`, read now. Nil when neither yields a usable key.
    /// For direct callers outside the environment projection; the projection additionally reports failures.
    public var resolvedAPIKey: String? {
        try? ProviderAPIKeyFile.resolve(config: self)?.get()
    }

    /// Whether a provider-level key is configured inline or as a file, without reading the file.
    public var hasConfiguredAPIKey: Bool {
        self.sanitizedAPIKey != nil || self.sanitizedAPIKeyFile != nil
    }
}
