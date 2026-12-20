import Foundation

/// Gnoix 内置网络代理加密持久化仓库（敏感凭据与订阅链接全部存于 GnoixVault AES-256-GCM）。
@MainActor
public final class ProxyStorage {
    public static let shared = ProxyStorage()

    private enum VaultPurpose {
        static let subscriptions = "proxy.vpn.subscriptions.v1"
        static let nodes = "proxy.vpn.nodes.v1"
        static let rules = "proxy.vpn.rules.v1"
        static let settings = "proxy.vpn.settings.v1"
    }

    private init() {}

    public func loadSubscriptions() -> [ProxySubscription] {
        load(purpose: VaultPurpose.subscriptions) ?? []
    }

    public func saveSubscriptions(_ items: [ProxySubscription]) {
        save(items, purpose: VaultPurpose.subscriptions)
    }

    public func loadNodes() -> [ProxyNode] {
        load(purpose: VaultPurpose.nodes) ?? []
    }

    public func saveNodes(_ items: [ProxyNode]) {
        save(items, purpose: VaultPurpose.nodes)
    }

    public func loadRules() -> [ProxyRule] {
        load(purpose: VaultPurpose.rules) ?? []
    }

    public func saveRules(_ items: [ProxyRule]) {
        save(items, purpose: VaultPurpose.rules)
    }

    public func loadSettings() -> ProxySettings {
        load(purpose: VaultPurpose.settings) ?? ProxySettings()
    }

    public func saveSettings(_ settings: ProxySettings) {
        save(settings, purpose: VaultPurpose.settings)
    }

    private func load<T: Decodable>(purpose: String) -> T? {
        guard let data = GnoixVault.shared.read(purpose: purpose) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func save<T: Encodable>(_ value: T, purpose: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        do {
            try GnoixVault.shared.store(purpose: purpose, data: data)
        } catch {
            NSLog("[ProxyStorage] ⚠️ Vault 写入失败 (%@): %@", purpose, ProxyLogRedactor.redact(error.localizedDescription))
        }
    }
}
