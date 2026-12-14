import Foundation

/// 轻量级中文拼音搜索匹配器：支持全拼、首字母缩写以及输入法未上屏带空格拼音（如 "wei xin" / "wx"），内置线程安全内存缓存
public enum PinyinSearchMatcher {
    private struct PinyinIndex {
        let fullNoSpace: String
        let initials: String
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: PinyinIndex] = [:]
    private static let maxCacheEntries = 2048

    /// 判断候选文本是否匹配搜索词（支持字面匹配、无空格全拼及首字母缩写）
    public static func matches(_ text: String?, query: String) -> Bool {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return true }
        guard let text, !text.isEmpty else { return false }

        // 归一化搜索词：去掉输入法未上屏时的空格与分词符（如 "wei xin" / "xi'an"）
        let compactQuery = compactSearchToken(trimmedQuery)
        guard !compactQuery.isEmpty else { return true }

        // 1. 快速路径：原文子串（忽略大小写）或去空格匹配
        if text.localizedCaseInsensitiveContains(trimmedQuery) {
            return true
        }
        let compactText = compactSearchToken(text)
        if !compactText.isEmpty && compactText.contains(compactQuery) {
            return true
        }

        // 2. 仅当搜索词含英文字母且目标文本包含非 ASCII 字符（如中文）时才构建拼音索引
        guard containsASCIILetter(compactQuery), containsNonASCII(text) else {
            return false
        }

        let index = pinyinIndex(for: text)
        return index.fullNoSpace.contains(compactQuery) || index.initials.contains(compactQuery)
    }

    /// 任意候选字段命中即返回 true
    public static func matchesAny(_ candidates: [String?], query: String) -> Bool {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return true }
        for candidate in candidates {
            if matches(candidate, query: trimmedQuery) {
                return true
            }
        }
        return false
    }

    // MARK: - 内部缓存与分词转换

    private static func pinyinIndex(for text: String) -> PinyinIndex {
        cacheLock.lock()
        if let hit = cache[text] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let built = buildPinyinIndex(for: text)

        cacheLock.lock()
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[text] = built
        cacheLock.unlock()

        return built
    }

    private static func buildPinyinIndex(for text: String) -> PinyinIndex {
        var fullNoSpace = ""
        var initials = ""

        var asciiRun = ""
        var nonASCIIRun = ""

        func flushASCIIRun() {
            guard !asciiRun.isEmpty else { return }
            let lower = asciiRun.lowercased()
            fullNoSpace.append(lower)
            initials.append(lower)
            asciiRun.removeAll(keepingCapacity: true)
        }

        func flushNonASCIIRun() {
            guard !nonASCIIRun.isEmpty else { return }
            // 整段送入 CFStringTransform，提升多音词（如「音乐」-> "yin yue"）转换准确率
            let mutable = NSMutableString(string: nonASCIIRun)
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
            let latin = (mutable as String).lowercased()

            for token in latin.components(separatedBy: CharacterSet.alphanumerics.inverted) where !token.isEmpty {
                fullNoSpace.append(token)
                if let first = token.first {
                    initials.append(first)
                }
            }
            nonASCIIRun.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                flushNonASCIIRun()
                if CharacterSet.alphanumerics.contains(scalar) {
                    asciiRun.unicodeScalars.append(scalar)
                } else {
                    flushASCIIRun()
                }
            } else {
                flushASCIIRun()
                nonASCIIRun.unicodeScalars.append(scalar)
            }
        }
        flushASCIIRun()
        flushNonASCIIRun()

        return PinyinIndex(fullNoSpace: fullNoSpace, initials: initials)
    }

    private static func compactSearchToken(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
    }

    private static func containsASCIILetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
        }
    }

    private static func containsNonASCII(_ text: String) -> Bool {
        text.unicodeScalars.contains { !$0.isASCII }
    }
}
