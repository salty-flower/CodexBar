import Foundation

public enum ProviderEnvironmentResolver {
    public static func resolve(
        base: [String: String],
        provider: UsageProvider,
        config: ProviderConfig?,
        selectedAccount: ProviderTokenAccount?) -> [String: String]
    {
        var environment = ProviderConfigEnvironment.applyProviderConfigOverrides(
            base: base,
            provider: provider,
            config: config)
        guard let selectedAccount else { return environment }

        // A selected token account supplies its own credential, so the provider-level key file is not consulted.
        environment.removeValue(forKey: ProviderAPIKeyFile.failureEnvironmentKey)
        TokenAccountSupportCatalog.scrubEnvironmentForSelectedAccount(
            &environment,
            provider: provider,
            token: selectedAccount.token)
        if let override = TokenAccountSupportCatalog.envOverride(
            for: provider,
            token: selectedAccount.token)
        {
            environment.merge(override) { _, selectedAccountValue in selectedAccountValue }
        }
        ProviderDescriptorRegistry.descriptor(for: provider).credentials?.applySelectedAccount(
            environment: &environment,
            account: selectedAccount)
        return environment
    }
}
