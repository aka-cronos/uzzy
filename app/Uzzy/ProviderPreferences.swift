import Foundation
import UzzyCore

/// Which providers have a card, and the cards' order. Only provider
/// identifiers are stored: never quotas, tokens or account data.
enum ProviderPreferences {
    static let claudeKey = "showClaude"
    static let codexKey = "showCodex"
    static let cursorKey = "showCursor"
    static let antigravityKey = "showAntigravity"
    static let orderKey = "providerOrder"

    static func key(for provider: Provider) -> String {
        switch provider {
        case .claude: claudeKey
        case .codex: codexKey
        case .cursor: cursorKey
        case .antigravity: antigravityKey
        }
    }

    static func hasSavedPreferences(in defaults: UserDefaults) -> Bool {
        Provider.allCases.contains { defaults.object(forKey: key(for: $0)) != nil }
    }

    static func enabledProviders(in defaults: UserDefaults) -> Set<Provider> {
        Set(Provider.allCases.filter { provider in
            let key = key(for: provider)
            return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
        })
    }

    static func setEnabled(_ enabled: Bool, for provider: Provider, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: key(for: provider))
    }

    static func saveEnabledProviders(_ enabled: Set<Provider>, in defaults: UserDefaults) {
        for provider in Provider.allCases {
            defaults.set(enabled.contains(provider), forKey: key(for: provider))
        }
    }

    static func order(in defaults: UserDefaults) -> [Provider] {
        Provider.order(restoring: defaults.object(forKey: orderKey))
    }

    static func save(_ order: [Provider], in defaults: UserDefaults) {
        defaults.set(order.map(\.identifier), forKey: orderKey)
    }
}
