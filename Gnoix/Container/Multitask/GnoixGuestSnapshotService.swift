//
//  GnoixGuestSnapshotService.swift
//  Gnoix
//
//  客态静态快照通道：
//  远程 Scene 在宿主侧只能拿到 _UISceneHostingController 的投影视图，
//  drawHierarchy 只会得到黑图。因此切换器需要的静态画面必须由客态子进程自己截取：
//    宿主 Darwin 通知点名请求 -> 客态截取本进程窗口 -> 写回共享文件 -> 通知宿主读取。
//  通知名按会话 dataUUID 隔离，多个客态子进程互不干扰。
//
//  内存与磁盘生命周期：
//  - 图片缓存按数量 + 估算字节双重上限淘汰，20 秒后自动释放
//  - 收到内存警告 / 宿主进入后台时立即清空图片缓存
//  - 会话结束、宿主启动时清理对应的 <uuid>.snapshot.jpg / .snapshot.req 文件
//

import Foundation
import UIKit

final class GnoixGuestSnapshotService {

    static let shared = GnoixGuestSnapshotService()

    private let requestPrefix = "cn.oily.gnoix.multitask.snapshot.req."
    private let donePrefix = "cn.oily.gnoix.multitask.snapshot.done."
    private let cacheValidity: TimeInterval = 120
    private let requestTimeout: TimeInterval = 1.1
    /// 最多同时缓存 4 张画面（1x 全屏约 1~6MB），总量再限制到 32MB
    private let maxCacheCount = 8
    private let maxCacheBytes = 64 * 1024 * 1024

    private struct Waiter {
        let id: UUID
        /// 客态来不及响应时（常见于已最小化 / 后台的会话）沿用的上一次快照，
        /// 保证卡片始终是快照形态，而不是退化成图标占位
        let fallback: UIImage?
        let completion: (UIImage?) -> Void
    }

    private struct CachedImage {
        let image: UIImage
        let date: Date

        var estimatedBytes: Int {
            Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        }
    }

    private var waiters: [String: [Waiter]] = [:]
    private var registeredKeys: Set<String> = []
    private var cache: [String: CachedImage] = [:]
    private var decodingKeys: Set<String> = []
    private let decodeQueue = DispatchQueue(label: "cn.oily.gnoix.snapshot.decode", qos: .userInitiated)
    private var pruneWorkItem: DispatchWorkItem?
    private var cleanupWorkItem: DispatchWorkItem?
    private var didPrepare = false

    private init() {}

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 生命周期

    /// 宿主启动时调用一次：清理上次遗留的快照文件，并开始监听会话 / 内存变化
    func prepare() {
        guard !didPrepare else { return }
        didPrepare = true

        let center = NotificationCenter.default
        center.addObserver(self,
                           selector: #selector(handleMemoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification,
                           object: nil)
        center.addObserver(self,
                           selector: #selector(handleEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification,
                           object: nil)
        center.addObserver(self,
                           selector: #selector(handleSessionsChanged),
                           name: .gnoixMultitaskSessionsDidChange,
                           object: nil)

        // 冷启动时没有任何会话，先清空上一轮遗留文件
        cleanupStaleFiles(keeping: [])
        NSLog("[TaskSwitcher] 快照服务就绪，已清理历史快照文件")
    }

    /// 立即丢弃某个会话的快照缓存与磁盘文件（关闭卡片 / 会话终止时调用）
    func forget(dataUUID: String) {
        let key = sanitize(dataUUID)
        guard key.count > 0 else { return }

        cache.removeValue(forKey: key)
        waiters.removeValue(forKey: key)
        NSLog("[TaskSwitcher] 释放快照缓存 %@", key)

        let directory = snapshotDirectory
        let manager = FileManager.default
        for suffix in [".snapshot.jpg", ".snapshot.req"] {
            try? manager.removeItem(atPath: (directory as NSString).appendingPathComponent(key + suffix))
        }
    }

    @objc private func handleSessionsChanged() {
        cleanupWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let activeKeys = Set(GnoixMultitaskManager.shared.sessions
                    .filter { $0.isRunning || $0.isTerminatedInBackground }
                    .map(\.id))
                self.cleanupStaleFiles(keeping: activeKeys)
            }
        }
        cleanupWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    @objc private func handleMemoryWarning() {
        NSLog("[TaskSwitcher] 收到内存警告，清空 %ld 张快照缓存", cache.count)
        cache.removeAll()
    }

    @objc private func handleEnterBackground() {
        // 宿主进入后台后立即释放内存中的快照位图（最多约 64MB）；磁盘文件保留，
        // 回到前台切换器仍可直接从磁盘懒加载，避免长时间后台被 jetsam 回收。
        let count = cache.count
        cache.removeAll()
        NSLog("[TaskSwitcher] 宿主进入后台，已释放 %ld 张快照内存缓存（磁盘快照保留）", count)
    }

    // MARK: - 对外接口

    /// 同步读取上一次快照（内存或磁盘），用于打开切换器时立即铺满卡片，不等待客态。
    /// 磁盘快照是我们自己写入并校验过的，这里不再做空白检测，避免主线程强制解码。
    func cachedSnapshot(for dataUUID: String) -> UIImage? {
        let key = sanitize(dataUUID)
        guard key.count > 0 else { return nil }
        if let cached = cache[key] { return cached.image }
        guard let image = UIImage(contentsOfFile: snapshotPath(for: key)) else { return nil }
        cache[key] = CachedImage(image: image, date: Date())
        pruneCache()
        scheduleCachePrune()
        return image
    }

    /// 请求某个会话的静态画面。回调一定在主线程，失败/超时回调 nil。
    /// - Parameters:
    ///   - maxCacheAge: 允许直接复用缓存的时长；传 nil 用默认缓存有效期
    ///   - preferStale: 已最小化/后台的会话直接使用上一次快照，避免为了等新图先显示图标占位
    func request(dataUUID: String,
                 allowCache: Bool = true,
                 maxCacheAge: TimeInterval? = nil,
                 preferStale: Bool = false,
                 completion: @escaping (UIImage?) -> Void) {
        prepare()

        let key = sanitize(dataUUID)
        guard key.count > 0 else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        pruneCache()

        let cacheWindow = maxCacheAge ?? cacheValidity
        if allowCache, let cached = cache[key], Date().timeIntervalSince(cached.date) < cacheWindow {
            NSLog("[TaskSwitcher] 客态快照命中缓存 %@", key)
            DispatchQueue.main.async { completion(cached.image) }
            return
        }

        let path = snapshotPath(for: key)
        // 先取上一张快照作为兜底，再删文件发起新请求
        var fallback = cache[key]?.image
        if fallback == nil,
           let previous = UIImage(contentsOfFile: path),
           !Self.isLikelyBlank(previous) {
            fallback = previous
        }
        if preferStale, let fallback {
            NSLog("[TaskSwitcher] 最小化会话沿用上一次快照 %@", key)
            cache[key] = CachedImage(image: fallback, date: Date())
            scheduleCachePrune()
            // 必须异步回调：宿主此刻还没创建切换器视图，同步回调会丢掉这张图
            DispatchQueue.main.async { completion(fallback) }
            return
        }

        try? FileManager.default.removeItem(atPath: path)

        registerObserverIfNeeded(for: key)

        let waiterID = UUID()
        waiters[key, default: []].append(Waiter(id: waiterID, fallback: fallback, completion: completion))
        NSLog("[TaskSwitcher] 请求客态快照 %@", key)

        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
            self?.finishWaiter(key: key, id: waiterID, image: nil)
        }

        // 客态写文件 + done 通知通常 100ms 内完成；再补几次文件检查，避免通知偶发丢失
        for delay in [0.15, 0.35, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.loadFileIfReady(key: key)
            }
        }

        // 通知偶发丢失时的兜底：写请求文件，客态会低频检查该文件的修改时间
        let directory = (snapshotPath(for: key) as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let requestPath = (directory as NSString).appendingPathComponent(key + ".snapshot.req")
        try? Data("\(Date().timeIntervalSince1970)".utf8)
            .write(to: URL(fileURLWithPath: requestPath), options: .atomic)

        postDarwinNotification(requestPrefix + key)
    }

    /// 8×8 采样，过滤全透明 / 纯黑这类明显没有抓到画面的图片
    static func isLikelyBlank(_ image: UIImage?) -> Bool {
        guard let image else { return true }

        let size = CGSize(width: 8, height: 8)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let cg = small.cgImage, let data = cg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return false }

        let bytesPerPixel = max(cg.bitsPerPixel / 8, 1)
        let rowBytes = cg.bytesPerRow
        var minL = 255
        var maxL = 0
        var visible = 0
        var total = 0
        for y in 0..<8 {
            for x in 0..<8 {
                let offset = y * rowBytes + x * bytesPerPixel
                guard offset + 3 < CFDataGetLength(data) else { continue }
                let r = Int(ptr[offset])
                let g = Int(ptr[offset + 1])
                let b = Int(ptr[offset + 2])
                let a = Int(ptr[offset + 3])
                if a < 8 { continue }
                let l = (r * 30 + g * 59 + b * 11) / 100
                minL = min(minL, l)
                maxL = max(maxL, l)
                visible += 1
                total += l
            }
        }
        if visible == 0 { return true }
        if maxL - minL < 6 && total / visible < 18 { return true }
        return false
    }

    // MARK: - Darwin 通知

    fileprivate func handleDarwinNotification(_ name: String) {
        guard name.hasPrefix(donePrefix) else { return }
        let key = String(name.dropFirst(donePrefix.count))
        loadFileIfReady(key: key)
    }

    private func registerObserverIfNeeded(for key: String) {
        guard !registeredKeys.contains(key) else { return }
        registeredKeys.insert(key)
        let name = donePrefix + key
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        Unmanaged.passUnretained(self).toOpaque(),
                                        { _, observer, name, _, _ in
            guard let observer, let name else { return }
            let service = Unmanaged<GnoixGuestSnapshotService>.fromOpaque(observer).takeUnretainedValue()
            let rawName = name.rawValue as String
            DispatchQueue.main.async {
                service.handleDarwinNotification(rawName)
            }
        },
                                        name as CFString,
                                        nil,
                                        .deliverImmediately)
    }

    private func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString),
                                             nil,
                                             nil,
                                             true)
    }

    // MARK: - 缓存淘汰

    private func pruneCache(force: Bool = false) {
        let now = Date()
        let before = cache.count

        cache = cache.filter { key, value in
            force ? false : now.timeIntervalSince(value.date) < cacheValidity
        }

        if !force {
            // 数量上限：优先保留最新的
            if cache.count > maxCacheCount {
                let keep = cache.sorted { $0.value.date > $1.value.date }.prefix(maxCacheCount)
                cache = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
            // 字节上限：从最旧的开始淘汰
            var totalBytes = cache.values.reduce(0) { $0 + $1.estimatedBytes }
            if totalBytes > maxCacheBytes {
                for entry in cache.sorted(by: { $0.value.date < $1.value.date }) {
                    if totalBytes <= maxCacheBytes { break }
                    totalBytes -= entry.value.estimatedBytes
                    cache.removeValue(forKey: entry.key)
                }
            }
        }

        let removed = before - cache.count
        if removed > 0 {
            NSLog("[TaskSwitcher] 淘汰快照缓存 %ld 张，剩余 %ld 张 / %.1fMB",
                  removed, cache.count, Double(cache.values.reduce(0) { $0 + $1.estimatedBytes }) / 1024 / 1024)
        }
    }

    /// 缓存到期后按条目淘汰（不误清刚写入的新图），若仍有未过期缓存则续约下一次清理
    private func scheduleCachePrune() {
        pruneWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pruneCache(force: false)
            if !self.cache.isEmpty {
                self.scheduleCachePrune()
            }
        }
        pruneWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cacheValidity + 1, execute: work)
    }

    // MARK: - 文件读写

    private func sanitize(_ raw: String) -> String {
        raw.replacingOccurrences(of: "/", with: "_")
    }

    private var snapshotDirectory: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("MultitaskControl").path
    }

    private func snapshotPath(for key: String) -> String {
        (snapshotDirectory as NSString).appendingPathComponent(key + ".snapshot.jpg")
    }

    /// 清理不再需要的快照文件；keep 为空表示全部清理（冷启动）
    private func cleanupStaleFiles(keeping sessionIDs: Set<String>) {
        let keep = Set(sessionIDs.map { sanitize($0) })
        let directory = snapshotDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }

        var removed = 0
        for name in names {
            let key: String
            if name.hasSuffix(".snapshot.jpg") {
                key = String(name.dropLast(".snapshot.jpg".count))
            } else if name.hasSuffix(".snapshot.req") {
                key = String(name.dropLast(".snapshot.req".count))
            } else {
                continue
            }
            if !keep.contains(key) {
                try? FileManager.default.removeItem(atPath: (directory as NSString).appendingPathComponent(name))
                removed += 1
            }
        }
        if removed > 0 {
            NSLog("[TaskSwitcher] 清理快照文件 %d 个", removed)
        }

        // 同时丢弃已经没有对应会话的内存快照
        let before = cache.count
        cache = cache.filter { keep.contains($0.key) }
        if cache.count != before {
            NSLog("[TaskSwitcher] 清理失效快照缓存 %ld 张，剩余 %ld 张", before - cache.count, cache.count)
        }
    }

    private func loadFileIfReady(key: String) {
        guard waiters[key]?.isEmpty == false else { return }
        guard !decodingKeys.contains(key) else { return }
        let path = snapshotPath(for: key)
        guard FileManager.default.fileExists(atPath: path) else { return }

        decodingKeys.insert(key)
        decodeQueue.async { [weak self] in
            guard let raw = UIImage(contentsOfFile: path), !Self.isLikelyBlank(raw) else {
                DispatchQueue.main.async {
                    self?.decodingKeys.remove(key)
                }
                return
            }
            // 在后台完成预解码，避免回传主线程贴图时触发同步 JPEG 解码掉帧
            let decoded = raw.preparingForDisplay() ?? raw
            DispatchQueue.main.async {
                guard let self else { return }
                self.decodingKeys.remove(key)
                guard self.waiters[key]?.isEmpty == false else { return }
                self.finish(key: key, image: decoded)
            }
        }
    }

    private func finishWaiter(key: String, id: UUID, image: UIImage?) {
        guard var list = waiters[key], let index = list.firstIndex(where: { $0.id == id }) else { return }
        let waiter = list.remove(at: index)
        if list.isEmpty {
            waiters.removeValue(forKey: key)
        } else {
            waiters[key] = list
        }
        let finalImage = image ?? waiter.fallback
        if let finalImage {
            cache[key] = CachedImage(image: finalImage, date: Date())
            scheduleCachePrune()
        }
        if image == nil {
            NSLog("[TaskSwitcher] 客态快照超时 %@，%@", key, waiter.fallback == nil ? "无历史快照" : "沿用上一次快照")
        }
        waiter.completion(finalImage)
    }

    private func finish(key: String, image: UIImage?) {
        guard let list = waiters.removeValue(forKey: key) else { return }
        if let image {
            cache[key] = CachedImage(image: image, date: Date())
            NSLog("[TaskSwitcher] 客态快照已写入缓存 %@ (%.1fMB)",
                  key, Double(Int(image.size.width * image.scale * image.size.height * image.scale * 4)) / 1024 / 1024)
            scheduleCachePrune()
        }
        for waiter in list {
            waiter.completion(image)
        }
    }
}
