import Foundation
import UIKit
import ImageIO
import CommonCrypto
import Kingfisher

/// 自动解密图片处理器 (支持 AES-128-CBC 等加密图源，并支持解密后安全下采样)
/// 当图片为加密数据时自动识别并解密，正常图片直接透传或按需安全下采样，确保零报错与高帧率
public struct AutoDecryptImageProcessor: ImageProcessor {
    public static let `default` = AutoDecryptImageProcessor()
    public static let poster = AutoDecryptImageProcessor(maxPixelSize: 640)
    public static let banner = AutoDecryptImageProcessor(maxPixelSize: 1200)

    public let maxPixelSize: CGFloat?
    public let identifier: String

    public struct AESKeyIVPair: Equatable {
        public let key: Data
        public let iv: Data
        
        init(key: Data, iv: Data) {
            self.key = key
            self.iv = iv
        }
    }
    
    private static let lock = NSLock()
    
    /// 已注册的 AES 密钥对列表 (初始内置黄果短剧等知名源的 AES 密钥)
    private static var _registeredKeys: [AESKeyIVPair] = [
        // 黄果短剧 AES-128-CBC 密钥: AES_KEY="f5d965df75336270", AES_IV="97b60394abc2fbe1"
        AESKeyIVPair(
            key: Data("f5d965df75336270".utf8),
            iv: Data("97b60394abc2fbe1".utf8)
        )
    ]
    
    public static var registeredKeys: [AESKeyIVPair] {
        lock.lock()
        defer { lock.unlock() }
        return _registeredKeys
    }
    
    /// 允许外部或 JS 爬虫动态注册新的解密密钥
    public static func registerKey(key: String, iv: String) {
        guard let kData = key.data(using: .utf8), let ivData = iv.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        let pair = AESKeyIVPair(key: kData, iv: ivData)
        if !_registeredKeys.contains(pair) {
            _registeredKeys.append(pair)
        }
    }
    
    public init(maxPixelSize: CGFloat? = nil) {
        self.maxPixelSize = maxPixelSize
        if let maxPixelSize {
            self.identifier = "cn.oily.AutoDecryptImageProcessor.max\(Int(maxPixelSize))"
        } else {
            self.identifier = "cn.oily.AutoDecryptImageProcessor"
        }
    }
    
    public func process(item: ImageProcessItem, options: KingfisherParsedOptionsInfo) -> KFCrossPlatformImage? {
        let createOptions = ImageCreatingOptions(
            scale: options.scaleFactor,
            duration: 0.0,
            preloadAll: options.preloadAllAnimationData,
            onlyFirstFrame: options.onlyLoadFirstFrame
        )
        switch item {
        case .image(let image):
            return image.kf.scaled(to: options.scaleFactor)
            
        case .data(let data):
            // 1. 解析出可读的图片二进制（标准图片直通；非标准尝试 AES 解密）
            let resolvedData: Data
            if isRecognizedImageFormat(data) {
                resolvedData = data
            } else if let decrypted = tryDecryptImageData(data) {
                resolvedData = decrypted
            } else {
                resolvedData = data
            }

            // 2. 仅对标准静态大图按需安全下采样，避免 CGImageSourceCreateThumbnailAtIndex 报错刷屏
            if let maxPixelSize,
               isRecognizedImageFormat(resolvedData),
               let downsampled = safeDownsample(data: resolvedData, maxPixelSize: maxPixelSize, scale: options.scaleFactor) {
                return downsampled
            }

            // 3. 常规解码兜底
            return KingfisherWrapper.image(data: resolvedData, options: createOptions)
        }
    }

    private func tryDecryptImageData(_ data: Data) -> Data? {
        guard data.count >= 16, data.count % 16 == 0 else { return nil }
        let keys = Self.registeredKeys
        for pair in keys {
            if let decryptedData = decryptAES128CBC(data: data, key: pair.key, iv: pair.iv),
               isRecognizedImageFormat(decryptedData) {
                return decryptedData
            }
        }
        return nil
    }

    /// 安全下采样：仅当源图确实大于目标像素且为单帧可解码图像时才生成缩略图，失败返回 nil 自动回退标准解码
    private func safeDownsample(data: Data, maxPixelSize: CGFloat, scale: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        // 动图直接走常规路径
        guard CGImageSourceGetCount(source) == 1 else {
            return nil
        }
        // 读取原始像素尺寸；若原图已足够小，直接走常规解码更快且零额外开销
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = props[kCGImagePropertyPixelHeight] as? CGFloat {
            guard width > 0, height > 0 else { return nil }
            if max(width, height) <= maxPixelSize {
                return nil
            }
        } else {
            return nil
        }

        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
    }
    
    /// 校验二进制数据是否为标准图片头部魔数 (JPEG, PNG, GIF, WEBP)
    private func isRecognizedImageFormat(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        // JPEG: FF D8 FF
        if data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
            return true
        }
        // PNG: 89 50 4E 47
        if data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 {
            return true
        }
        // GIF: 47 49 46 38
        if data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x38 {
            return true
        }
        // WEBP: 52 49 46 46 (RIFF)
        if data.count >= 12 && data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46 {
            return true
        }
        return false
    }
    
    /// AES-128-CBC 硬件加速解密
    private func decryptAES128CBC(data: Data, key: Data, iv: Data) -> Data? {
        guard data.count % 16 == 0 else { return nil }
        
        var decryptedData = Data(count: data.count)
        var numBytesDecrypted: size_t = 0
        
        let status = data.withUnsafeBytes { dataBytes in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    decryptedData.withUnsafeMutableBytes { decBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            0, // 0 = 无填充模式 (解密出原始图片二进制，适用于整块加密图片)
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            dataBytes.baseAddress,
                            data.count,
                            decBytes.baseAddress,
                            decBytes.count,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }
        
        guard status == kCCSuccess else { return nil }
        decryptedData.count = numBytesDecrypted
        return decryptedData
    }
}
