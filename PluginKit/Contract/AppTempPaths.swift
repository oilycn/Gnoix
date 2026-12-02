import Foundation

public enum AppTempPaths {
    public static let exportDirectoryName = "gnoix_exports"
    public static let legacyExportDirectoryName = "wftv_exports"

    public static var temporaryDirectory: URL {
        FileManager.default.temporaryDirectory
    }

    public static var exportDirectoryURL: URL {
        temporaryDirectory.appendingPathComponent(exportDirectoryName, isDirectory: true)
    }

    public static func makeExportFileURL(fileName: String) throws -> URL {
        // 清理旧版可能遗留的 wftv_exports 目录
        let legacyDir = temporaryDirectory.appendingPathComponent(legacyExportDirectoryName, isDirectory: true)
        if FileManager.default.fileExists(atPath: legacyDir.path) {
            try? FileManager.default.removeItem(at: legacyDir)
        }
        
        try ensureDirectoryExists(at: exportDirectoryURL)
        return exportDirectoryURL.appendingPathComponent(fileName)
    }

    public static func ensureDirectoryExists(at url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue { return }
            try FileManager.default.removeItem(at: url)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
