//
//  GnoixDeveloperServicesBridge.swift
//  Gnoix
//
//  宿主侧开发者服务桥接实现：向插件暴露 DDI 自动挂载能力。
//

import Foundation
import GnoixPluginKit

@MainActor
final class GnoixDeveloperServicesBridge: GnoixDeveloperServicesProviding {
    static let shared = GnoixDeveloperServicesBridge()

    private init() {}

    var developerDiskImageStatusText: String {
        GnoixDeveloperDiskImageManager.shared.statusText
    }

    func ensureDeveloperDiskImageMounted() async throws {
        let pairing = AutoSignManager.shared.pairingFile
            ?? PairingCloudBackupManager.shared.restorePairingFile()
        guard let pairing, pairing.hasValidCredentials else {
            throw NSError(
                domain: "GnoixDeveloperServices",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "宿主尚未导入有效配对凭证，无法挂载开发者镜像 (DDI)"]
            )
        }
        try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing)
    }
}
