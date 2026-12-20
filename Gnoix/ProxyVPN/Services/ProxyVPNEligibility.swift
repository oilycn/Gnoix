import Foundation

/// 内置网络代理（GnoixProxyTunnel）运行资格与签名体检器。
///
/// 校验优先级：
/// 1. `PlugIns/GnoixProxyTunnel.appex` 是否存在于宿主安装包中；
/// 2. 宿主 `embedded.mobileprovision` 是否具备 `packet-tunnel-provider` 权限；
/// 3. 扩展 `embedded.mobileprovision`（若已嵌入）是否具备 `packet-tunnel-provider` 权限；
/// 4. 探测是否存在可共同访问的 `App Group`（无共同 App Group 时自动降级为扩展私有沙盒 + IPC 通道，不阻塞可用性）。
@MainActor
public final class ProxyVPNEligibility: ObservableObject {
    public static let shared = ProxyVPNEligibility()

    public enum StorageMode: Equatable {
        case sharedAppGroup(id: String)
        case extensionPrivateSandbox

        public var summaryText: String {
            switch self {
            case .sharedAppGroup(let id): return "共享容器 (\(id))"
            case .extensionPrivateSandbox: return "单描述文件扩展沙盒 + IPC"
            }
        }
    }

    @Published public private(set) var extensionPresent: Bool = false
    @Published public private(set) var hostHasVPNEntitlement: Bool = false
    @Published public private(set) var extensionHasVPNEntitlement: Bool = true
    @Published public private(set) var isAvailable: Bool = false
    @Published public private(set) var unavailableReason: String? = nil
    @Published public private(set) var detailHint: String? = nil
    @Published public private(set) var storageMode: StorageMode = .extensionPrivateSandbox
    @Published public private(set) var resolvedAppGroupID: String? = nil
    /// 首次资格检查是否已完成；完成前 isAvailable 的默认值不代表真实不可用，UI 应保持中性态
    @Published public private(set) var hasCompletedInitialCheck: Bool = false

    private var hasLoadedOnce = false

    private init() {
        refresh(force: true)
    }

    public var extensionBundleURL: URL? {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL else { return nil }
        let url = pluginsURL.appendingPathComponent(ProxySharedConstants.extensionBundleName, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public var extensionBundleIdentifier: String {
        if let extURL = extensionBundleURL,
           let data = try? Data(contentsOf: extURL.appendingPathComponent("Info.plist")),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let bid = plist["CFBundleIdentifier"] as? String, !bid.isEmpty {
            return bid
        }
        return ProxySharedConstants.defaultExtensionBundleIdentifier()
    }

    public func refresh(force: Bool = false) {
        if hasLoadedOnce && !force {
            return
        }
        hasLoadedOnce = true

        let hostProvCandidates: [URL?] = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Optional(Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"))
        ]
        let hostEntitlements = hostProvCandidates.compactMap { $0 }.compactMap {
            ProxySharedConstants.readProvisionEntitlements(at: $0)
        }.first

        let extURL = extensionBundleURL
        let extPresent = (extURL != nil)
        let extEntitlements = extURL.flatMap {
            ProxySharedConstants.readProvisionEntitlements(at: $0.appendingPathComponent("embedded.mobileprovision"))
        }

        let customProxyProfileVPN: Bool = {
            guard let data = SigningEngine.shared.getCustomProxyExtensionProvisionData(),
                  let meta = SigningEngine.parseProvisionMetadata(from: data) else { return false }
            if let exp = meta.expirationDate, exp <= Date() { return false }
            return meta.hasVPN
        }()
        let hostVPN = ProxySharedConstants.entitlementsHavePacketTunnel(hostEntitlements) || customProxyProfileVPN
        let extVPN: Bool = {
            if let extEntitlements {
                return ProxySharedConstants.entitlementsHavePacketTunnel(extEntitlements)
            }
            return true
        }()

        // 计算共享 App Group（有共同可写组用共享容器；无 App Group 或单描述文件未声明时安全降级为扩展私有沙盒 + IPC）
        let hostGroups = Set(ProxySharedConstants.extractAppGroups(from: hostEntitlements))
        let extGroups = extEntitlements.map { Set(ProxySharedConstants.extractAppGroups(from: $0)) } ?? hostGroups
        let candidateGroups = Array(hostGroups.intersection(extGroups)).sorted()
        let accessibleGroup = ProxySharedConstants.resolveAccessibleAppGroup(candidates: candidateGroups)

        let nextStorageMode: StorageMode = accessibleGroup.map { .sharedAppGroup(id: $0.groupID) } ?? .extensionPrivateSandbox
        let nextAvailable: Bool
        let nextReason: String?
        let nextHint: String?

        if !extPresent {
            nextAvailable = false
            nextReason = "尚未安装 VPN 扩展组件"
            nextHint = "点击本页「下载并安装」获取扩展；需已导入含 VPN 权限的 P12 证书。"
        } else if !hostVPN {
            nextAvailable = false
            nextReason = "当前运行宿主的描述文件未包含 VPN（packet-tunnel-provider）权限"
            nextHint = "免费 Apple ID 或未开通 Network Extension 的证书无法启动内置网络代理；宿主的容器、多开与自签功能不受影响。如需开启，请使用含 VPN 权限的 P12 与描述文件重签宿主。"
        } else if !extVPN {
            nextAvailable = false
            nextReason = "内置代理扩展缺少 packet-tunnel-provider 权限签名"
            nextHint = "请在 P12 证书导入页面使用含 VPN 权限的描述文件重新签名安装宿主与扩展。"
        } else {
            nextAvailable = true
            nextReason = nil
            nextHint = nil
        }

        if extensionPresent != extPresent { extensionPresent = extPresent }
        if hostHasVPNEntitlement != hostVPN { hostHasVPNEntitlement = hostVPN }
        if extensionHasVPNEntitlement != extVPN { extensionHasVPNEntitlement = extVPN }
        if resolvedAppGroupID != accessibleGroup?.groupID { resolvedAppGroupID = accessibleGroup?.groupID }
        if storageMode != nextStorageMode { storageMode = nextStorageMode }
        if isAvailable != nextAvailable { isAvailable = nextAvailable }
        if unavailableReason != nextReason { unavailableReason = nextReason }
        if detailHint != nextHint { detailHint = nextHint }
        if !hasCompletedInitialCheck { hasCompletedInitialCheck = true }
    }
}
