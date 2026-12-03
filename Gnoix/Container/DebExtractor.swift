//
//  DebExtractor.swift
//  Gnoix
//
//  Debian 软件包 (.deb) 与 Tar/Gzip/XZ/Bzip2 动态库全兼容解压提取引擎
//

import Foundation

public enum DebExtractorError: LocalizedError {
    case invalidArArchive
    case dataTarNotFound
    case decompressionFailed(String)
    case noDylibFound
    case fileWriteFailed(String)
    
    public var errorDescription: String? {
        switch self {
        case .invalidArArchive:
            return "文件不是标准的 Debian (.deb) 软件包归档 (缺少 !<arch> 头)"
        case .dataTarNotFound:
            return "未在 deb 包中定位到有效的数据块 (data.tar.xz / data.tar.gz)"
        case .decompressionFailed(let detail):
            return "deb 内部数据流解压失败: \(detail)"
        case .noDylibFound:
            return "该 deb 包内未检测到任何可注入的 .dylib 动态库"
        case .fileWriteFailed(let detail):
            return "写入插件文件失败: \(detail)"
        }
    }
}

public final class DebExtractor {
    
    /// 从 .deb 文件中解包并提取所有 .dylib (以及配套 .plist) 到目标目录
    public static func extractDylibs(from debURL: URL, to destinationDir: URL) throws -> [String] {
        NSLog("[DebExtractor] 🚀 开始解析 deb 软件包: %@", debURL.lastPathComponent)
        
        let fileData = try Data(contentsOf: debURL)
        guard fileData.count >= 8 else {
            throw DebExtractorError.invalidArArchive
        }
        
        // 1. 验证 ar 文件头: "!<arch>\n" (8 字节)
        let headerMagic = String(data: fileData.subdata(in: 0..<8), encoding: .ascii) ?? ""
        guard headerMagic.hasPrefix("!<arch>") else {
            NSLog("[DebExtractor] ❌ ar 文件头魔数不符: %@", headerMagic)
            throw DebExtractorError.invalidArArchive
        }
        
        var offset = 8
        var dataTarData: Data? = nil
        var matchedEntryName: String = ""
        
        // 2. 遍历 ar 头部 (每个 entry header 为 60 字节)
        while offset + 60 <= fileData.count {
            let headerData = fileData.subdata(in: offset..<(offset + 60))
            guard let nameStr = String(data: headerData.subdata(in: 0..<16), encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let sizeStr = String(data: headerData.subdata(in: 48..<58), encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let size = Int(sizeStr), size >= 0 else {
                break
            }
            
            offset += 60
            guard offset + size <= fileData.count else { break }
            
            let contentData = fileData.subdata(in: offset..<(offset + size))
            let cleanName = nameStr.replacingOccurrences(of: "/", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            
            NSLog("[DebExtractor] 发现 ar 条目: name='%@' (clean='%@'), 大小: %ld 字节", nameStr, cleanName, size)
            
            // 匹配 data.tar 条目 (如 data.tar.xz, data.tar.gz, data.tar.bz2, data.tar.zst 或 data.tar)
            if cleanName.contains("data.tar") || nameStr.contains("data.tar") {
                dataTarData = contentData
                matchedEntryName = cleanName
                NSLog("[DebExtractor] ✅ 成功定位目标数据块: '%@' (%ld 字节)", cleanName, size)
                break
            }
            
            // ar 归档中若文件大小为奇数，末尾有 1 字节换行填充对齐
            offset += size + (size % 2)
        }
        
        guard let compressedData = dataTarData else {
            NSLog("[DebExtractor] ❌ 未能在 ar 归档中找到 data.tar* 条目")
            throw DebExtractorError.dataTarNotFound
        }
        
        // 3. 使用 GnoixDecompressor 万能引擎解压 (自动识别 Gzip, XZ, LZMA, Bzip2)
        let tarData: Data
        do {
            tarData = try GnoixDecompressor.decompressData(compressedData, hintName: matchedEntryName)
        } catch {
            NSLog("[DebExtractor] ❌ 解压数据流失败 (%@): %@", matchedEntryName, error.localizedDescription)
            throw DebExtractorError.decompressionFailed(error.localizedDescription)
        }
        
        NSLog("[DebExtractor] 🎉 数据流解压成功: %ld -> %ld 字节，准备提取 dylib...", compressedData.count, tarData.count)
        
        // 4. 从 Tar 归档流中提取 .dylib 和 .plist
        return try extractDylibsFromTar(tarData: tarData, to: destinationDir)
    }
    
    /// 从 Tar 归档数据流中提取目标动态库文件 (支持 GNU Tar LongLink 长路径)
    private static func extractDylibsFromTar(tarData: Data, to destinationDir: URL) throws -> [String] {
        var offset = 0
        var extractedNames: [String] = []
        var nextLongName: String? = nil
        let fm = FileManager.default
        try? fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        
        while offset + 512 <= tarData.count {
            let block = tarData.subdata(in: offset..<(offset + 512))
            
            // 连续的全 0 块表示 Tar 归档结束
            if block.allSatisfy({ $0 == 0 }) {
                break
            }
            
            // 文件名字段: 0..<100
            let nameData = block.subdata(in: 0..<100)
            let standardName = String(data: nameData, encoding: .ascii)?.split(separator: "\0").first.map(String.init) ?? ""
            
            // 大小字段: 124..<136 (八进制 ASCII)
            let sizeData = block.subdata(in: 124..<136)
            let sizeStr = String(data: sizeData, encoding: .ascii)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0 ")) ?? "0"
            let size = Int(sizeStr, radix: 8) ?? 0
            
            // 文件类型字段: 156 (1 byte, 48 '0' 或 0 为普通文件, 'L' 为 GNU LongLink)
            let type = block[156]
            
            offset += 512
            guard offset + size <= tarData.count else { break }
            
            let contentData = tarData.subdata(in: offset..<(offset + size))
            
            // 处理 GNU LongLink (保存长文件名供下一个 entry 使用)
            if type == 76 /* 'L' */ {
                if let longName = String(data: contentData, encoding: .utf8)?.split(separator: "\0").first.map(String.init) {
                    nextLongName = longName
                }
            } else {
                let actualName = nextLongName ?? standardName
                nextLongName = nil
                
                let isFile = (type == 48 || type == 0)
                let lowerName = actualName.lowercased()
                
                if isFile && (lowerName.hasSuffix(".dylib") || lowerName.hasSuffix(".plist")) {
                    let fileName = (actualName as NSString).lastPathComponent
                    if !fileName.isEmpty {
                        let destURL = destinationDir.appendingPathComponent(fileName)
                        do {
                            if fm.fileExists(atPath: destURL.path) {
                                try? fm.removeItem(at: destURL)
                            }
                            try contentData.write(to: destURL, options: .atomic)
                            if fileName.lowercased().hasSuffix(".dylib") {
                                extractedNames.append(fileName)
                                NSLog("[DebExtractor] ✅ 成功提取插件: %@ (来自: %@, 大小: %ld 字节)", fileName, actualName, contentData.count)
                            } else {
                                NSLog("[DebExtractor] ℹ️ 提取关联配置: %@", fileName)
                            }
                        } catch {
                            throw DebExtractorError.fileWriteFailed(error.localizedDescription)
                        }
                    }
                } else if isFile {
                    NSLog("[DebExtractor] 忽略非 dylib 文件: %@ (大小: %ld 字节)", actualName, size)
                }
            }
            
            // Tar 512 字节对齐
            let padding = (512 - (size % 512)) % 512
            offset += size + padding
        }
        
        if extractedNames.isEmpty {
            NSLog("[DebExtractor] ⚠️ 未在 Tar 包中发现任何 .dylib 文件")
            throw DebExtractorError.noDylibFound
        }
        
        return extractedNames
    }
}
