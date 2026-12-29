import DiagnosticsKit
import Foundation
import ImageIO
import SwiftUI

#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias PlatformImage = NSImage
#endif

public extension Image {
    init(platform image: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: image)
        #else
        self.init(nsImage: image)
        #endif
    }
}

/// 海报 / 剧照加载器：独立 URLSession + 磁盘 URLCache（512 MB）+ 内存解码缓存 + 请求去重。
///
/// 认证走 `Authorization` 头（token 不进 URL）；图片 URL 里带 `tag` query，
/// 服务端换图 → URL 变 → 缓存自动失效。
public final class ImagePipeline: @unchecked Sendable {
    public static let shared = ImagePipeline()
    public static let diskCapacityBytes = 512 * 1024 * 1024
    /// 图片失败日志节流：服务器掉线时一墙海报会瞬间刷出几百条 warning，
    /// 别把单文件 20MB / 总量 50MB 的诊断保留窗口全挤掉。
    private static let failureThrottle = DiagnosticThrottle(key: "image-load-failure", interval: 5)
    /// 磁盘命中的图超过这个年龄才在后台回源一次。默认 7 天。
    ///
    /// 为什么可以这么长：图片 URL 通常带 `tag`，服务端换图会改 URL（= 改缓存键），
    /// 本来就取不到旧图。这个阈值只为兜住**没有 tag 的 URL**，压住「永远不更新」。
    static let blobStalenessThreshold: TimeInterval = 7 * 24 * 60 * 60
    /// 同时在途的后台刷新上限。见 `revalidateIfStale` 的三道闸门。
    static let maxConcurrentRevalidations = 4
    /// 与 App 同 subsystem、独立 category：日志仍落在同一份 diagnostics.jsonl，
    /// 但包不反向依赖 App 层（AppDiagnostics）。
    private static let logger = DiagnosticLogger(category: "Image")
    /// 项目统一 UA（对齐 MoviePilot / Jellyfin 客户端的 OcPlay/版本 写法）。
    private static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "OcPlay/\(version) (ImagePipeline)"
    }()

    private let session: URLSession
    private let cache: URLCache
    /// 图片字节的自有磁盘缓存（离线出图靠它，不靠 `URLCache`——后者跨实例读不回来，
    /// 见 `ImageBlobStore` 的类型注释）。
    private let blobStore: ImageBlobStore
    private let lock = NSLock()
    private var cacheGeneration: UInt64 = 0
    /// 同一 URL + 认证头的进行中请求共享一个任务：列表滚动反复出现同一张图时不重复拉。
    private var inFlight: [String: InFlightRequest] = [:]
    /// 正在后台回源刷新的键（去重 + 并发上限，见 `revalidateIfStale`）。
    private var revalidatingKeys: Set<String> = []
    /// 解码后的图缓存（URLCache 存的是原始 data，这里省掉重复解码）。
    private let memoryCache = NSCache<NSString, PlatformImage>()
    /// 位图解码执行器（专用队列 + 并发上限）。见 `ImageDecoder`：解码不能就地同步做，
    /// 否则会占住 Swift 协作线程池的线程，拖慢全进程的 async 工作。
    private let decoder: ImageDecoder
    /// 按 host 的失败熔断器。**只在网络这一步之前**生效（见 `load` 里的闸门）：
    /// 内存命中在它之前返回，磁盘字节命中也在它之前返回，所以「断网但有缓存」
    /// 照常出图，熔断不会把离线能力一起关掉。
    private let breaker: ImageHostFailureBreaker
    /// 按 host 单调递增的恢复代次，以及正在等待该宿主恢复的失败视图（仅在网络/熔断失败时注册）。
    private var hostRecoveryEpochs: [String: UInt64] = [:]
    private var hostRecoveryWaiters: [String: [UUID: RecoveryWaiterSlot]] = [:]

    private final class RecoveryWaiterSlot: @unchecked Sendable {
        var continuation: CheckedContinuation<Bool, Never>?
        var settled = false
    }

    /// - Parameter protocolClasses: 额外的 `URLProtocol`（供测试挡掉真实网络）。
    ///
    ///   存在的理由是**可测性**：这个类最要紧的行为之一是「缓存命中时不等网络」，
    ///   而验证它需要一个**永不返回**的网络——只有替换协议类才做得到。
    ///   生产调用不传，保持默认行为。
    /// - Parameter breaker: host 级失败熔断器。测试传入阈值 1 / 冷却很短的小实例，
    ///   才能在一次失败之后立刻观察「跳过网络」的结果。
    public init(
        cacheDirectory: URL? = nil,
        decoder: ImageDecoder = .shared,
        protocolClasses: [AnyClass] = [],
        breaker: ImageHostFailureBreaker = ImageHostFailureBreaker()
    ) {
        self.decoder = decoder
        self.breaker = breaker
        // `CanonicalImageURLCache` 而不是裸 `URLCache`：把键里的服务器地址抹掉，
        // 否则同一台服务器换入口（局域网 ↔ Tailscale）会把每张图再下一遍。
        // 见 `CanonicalImageURLCache` 的类型注释。
        let cache = CanonicalImageURLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: Self.diskCapacityBytes,
            directory: cacheDirectory
                ?? OcPlayerStorage.cacheDirectory("ImageCache")
        )
        self.cache = cache
        let resolvedCacheDirectory = cacheDirectory ?? OcPlayerStorage.cacheDirectory("ImageCache")
        // 字节缓存与 URLCache 同目录下的 Blobs/：两者一起被「清空图片缓存」清掉，
        // 报体积时也能一起算。
        self.blobStore = ImageBlobStore(
            directory: resolvedCacheDirectory.appendingPathComponent("Blobs", isDirectory: true))
        // 一次性迁移只在生产默认目录下跑，且测试进程一律不跑（见
        // `shouldRunOneTimeMigrations`）——注入目录的都是测试，不该被迁移搅动，
        // 更不该让一条 `removeItem` 在测试进程里打到真实目录。
        if Self.shouldRunOneTimeMigrations(cacheDirectory: cacheDirectory) {
            let directory = resolvedCacheDirectory
            let blobs = blobStore
            Task.detached(priority: .utility) {
                Self.purgeLegacyKeysIfNeeded(cache: cache, defaults: .standard, directory: directory)
                // 键从「含服务器地址 + 含 App 版本」改成稳定键后，旧字节也读不到了
                // （文件名是键的哈希）。同样只在首次清一次，避免每次启动都清。
                Self.purgeStaleBlobsIfNeeded(store: blobs, defaults: .standard)
                // 缓存从 Application Support 搬到 Caches 之后，旧目录里的字节既不会被读、
                // 又会继续占着 iCloud 备份额度，首次启动直接清掉。
                Self.purgeLegacyImageCacheIfNeeded(
                    legacy: OcPlayerStorage.directory("ImageCache"),
                    current: directory,
                    defaults: .standard)
            }
        }
        let configuration = URLSessionConfiguration.default
        // 自动缓存经过 URLSession/CFNetwork 的请求副本，不能依赖它保留本地上下文。
        // fetch 显式用原请求读写 URLCache，服务器身份不会在桥接过程中丢失。
        configuration.urlCache = nil
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.httpAdditionalHeaders = [:]
        // 图片请求的超时收短：系统默认 60 秒，而图片是**可替代**资源——
        // 服务器连不上时，UI 宁可早点显示占位符，也不该让十几张海报各自挂一分钟。
        // 实测断网时 `-1005` 约 7 秒就返回，所以 15 秒足够覆盖慢速网络下的正常拉取。
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        if !protocolClasses.isEmpty {
            configuration.protocolClasses = protocolClasses
        }
        session = URLSession(configuration: configuration)
        // 解码位图缓存有硬上限：长会话反复刷库也不会无限累积内存。
        // cost 按像素字节数计（见 memoryCost），超限时 NSCache 自动淘汰最旧。
        memoryCache.totalCostLimit = 128 * 1024 * 1024
        memoryCache.countLimit = 500

        #if os(iOS) || os(tvOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearMemoryCache()
        }
        #endif
    }

    /// 一次性清理：图片缓存键从「完整 URL（含服务器地址）」改成规范化键后，
    /// **旧键永远命不中**，留着只是一堆谁也读不到的死数据（实测用户库上 110 MB）。
    /// 新键本来就要重新下载，所以这次清理**不额外增加任何下载**，只是顺手把
    /// 死数据删掉、把磁盘还给用户。
    ///
    /// 标记写进 UserDefaults：只做一次，之后每次启动不再碰缓存
    /// （否则用户每次开 App 缓存都被清空，等于没有缓存）。
    static func purgeLegacyKeysIfNeeded(
        cache: URLCache,
        defaults: UserDefaults,
        directory: URL
    ) {
        let markerKey = "dev.jumusu.ocplayer.imageCache.canonicalKeysV1"
        guard !defaults.bool(forKey: markerKey) else { return }
        cache.removeAllCachedResponses()
        defaults.set(true, forKey: markerKey)
        Self.logger.info("图片缓存键升级：已清空旧键缓存", fields: [
            "directory": .string(directory.lastPathComponent),
        ])
    }

    /// 一次性清理：键从「含服务器地址 + 含 App 版本」换成稳定键后，旧字节的文件名
    /// （键的哈希）再也命不中，留着只是死数据。与 `purgeLegacyKeysIfNeeded` 同理，
    /// 只在首次清一次——每次启动都清等于没有缓存。
    static func purgeStaleBlobsIfNeeded(store: ImageBlobStore, defaults: UserDefaults) {
        let markerKey = "dev.jumusu.ocplayer.imageCache.stableBlobKeysV1"
        guard !defaults.bool(forKey: markerKey) else { return }
        store.removeAll()
        defaults.set(true, forKey: markerKey)
        Self.logger.info("图片字节缓存键升级：已清空旧数据")
    }

    /// 一次性迁移是否该跑：只在**生产默认目录**下跑，且**绝不在测试进程里跑**。
    ///
    /// 后半条是硬要求，不是洁癖：`ImageDecoderTests` 会读 `ImagePipeline.shared`
    /// （`cacheDirectory == nil` = 默认目录），而这条迁移里有 `removeItem`。
    /// 实测发生过一次 —— 跑一遍 `swift test --package-path Packages/AppDesignKit`
    /// 就把开发机真实的 `Application Support/OcPlayer/ImageCache`（370 MB）删了。
    /// `RuntimeEnvironment.isRunningTests` 同时覆盖 `xcodebuild test`（AppTests）
    /// 与 `swift test`（SPM 包测试）两种跑法。
    static func shouldRunOneTimeMigrations(cacheDirectory: URL?) -> Bool {
        cacheDirectory == nil && !RuntimeEnvironment.isRunningTests
    }

    /// 一次性清理：缓存从 `Application Support` 搬到 `Caches` 之后，旧目录（`Cache.db`
    /// + `Blobs/`，实测曾达 370 MB）既不会再被读，还会继续进 iCloud 备份、且不受系统
    /// 回收。首次启动删掉，与上面两个迁移同理「只做一次」。
    ///
    /// 删之前必须过 `shouldRemoveLegacyImageCache(legacy:current:root:)` 那四道闸门 ——
    /// 这是一条 `removeItem`，判据错了就是删掉用户真正的缓存目录。
    ///
    /// `root` 可注入：生产不传（= 数据根），测试传自己的沙箱根。
    static func purgeLegacyImageCacheIfNeeded(
        legacy: URL,
        current: URL,
        defaults: UserDefaults,
        root: URL = OcPlayerStorage.defaultRoot
    ) {
        let markerKey = "dev.jumusu.ocplayer.imageCache.cachesRootV1"
        guard !defaults.bool(forKey: markerKey) else { return }
        if shouldRemoveLegacyImageCache(legacy: legacy, current: current, root: root) {
            do {
                try FileManager.default.removeItem(at: legacy)
                Self.logger.info("图片缓存迁到 Caches：已清理旧目录", fields: [
                    "legacy": .string(legacy.lastPathComponent),
                    "current": .string(current.path),
                ])
            } catch {
                // 删不掉不算故障：旧目录只是占地方，不影响新缓存工作。
                Self.logger.warning("图片缓存旧目录清理失败", fields: [
                    "legacy": .string(legacy.path),
                    "error": .string("\(error)"),
                ])
            }
        }
        // 与同文件另两个迁移一致：标记写在这里 ⇒ 只尝试一次，不会每次启动都去删。
        defaults.set(true, forKey: markerKey)
    }

    /// `removeItem` 前的四道闸门。**纯函数，便于直接断言**。
    ///
    /// 1. 末段必须叫 `ImageCache` —— 防有人把别的路径传进来；
    /// 2. 父目录必须正是 `root`（`Application Support/OcPlayer`）—— 限定删除范围；
    /// 3. `legacy != current` —— 防参数写反时把**新**目录删掉；
    /// 4. 目标确实存在且是目录 —— 不存在就不动（也让「跑两次」天然幂等）。
    static func shouldRemoveLegacyImageCache(legacy: URL, current: URL, root: URL) -> Bool {
        let legacyPath = legacy.standardizedFileURL.path
        let currentPath = current.standardizedFileURL.path
        guard legacy.standardizedFileURL.lastPathComponent == "ImageCache" else { return false }
        guard legacy.standardizedFileURL.deletingLastPathComponent().path
            == root.standardizedFileURL.path else { return false }
        guard legacyPath != currentPath else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: legacyPath, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return true
    }

    /// Current disk usage and the hard URLCache limit. The 512 MiB capacity is
    /// enforced by Foundation using its eviction policy, so long-running use is
    /// bounded even before a user requests an explicit clear.
    public var diskUsage: (usedBytes: Int, capacityBytes: Int) {
        (cache.currentDiskUsage + blobStore.totalBytes, Self.diskCapacityBytes)
    }

    /// Clears decoded bitmaps from memory.
    public func clearMemoryCache() {
        lock.lock()
        memoryCache.removeAllObjects()
        lock.unlock()
    }

    /// Clears both encoded response data and decoded bitmaps. URLCache and
    /// NSCache provide their own synchronization, so Settings can call this
    /// directly without reaching into the cache directory.
    public func clearCache() {
        lock.lock()
        cacheGeneration &+= 1
        let tasks = inFlight.values.map(\.task)
        inFlight.removeAll()
        cache.removeAllCachedResponses()
        memoryCache.removeAllObjects()
        lock.unlock()
        blobStore.removeAll()
        tasks.forEach { $0.cancel() }
    }

    /// 同步获取内存缓存中的位图（若存在）；未命中或未解码返回 nil。
    public func memoryCachedImage(url: URL, authHeader: String?, cacheScope: String? = nil, maxPixelSize: Int? = nil) -> PlatformImage? {
        let key = requestKey(url: url, authHeader: authHeader, cacheScope: cacheScope, maxPixelSize: maxPixelSize)
        return cachedImage(forKey: key)
    }

    /// **只读本地缓存**（内存 → 磁盘字节），命中就返回位图，**绝不发起网络请求**。
    ///
    /// 与 `load` 的区别只有一条，但这条很关键：`load` 在磁盘未命中时会去回源，
    /// 而这里不会。登录页的海报墙需要它——登录时可能根本没有可用会话、或服务器
    /// 不可达，而海报墙只是装饰：不该为它产生任何网络流量，也不该让登录页等一次
    /// 网络超时。墙上的图全部来自用户自己库里的历史缓存。
    ///
    /// 命中后照常写回内存缓存，所以同一张图第二次出现是纯内存命中。
    /// 取消（视图走掉）与真失败都收敛成 `nil`：调用方一律按「这张没有图」处理。
    public func cachedImage(url: URL, authHeader: String?, cacheScope: String? = nil, maxPixelSize: Int? = nil) async -> PlatformImage? {
        let key = requestKey(url: url, authHeader: authHeader, cacheScope: cacheScope, maxPixelSize: maxPixelSize)
        if let cached = cachedImage(forKey: key) {
            return cached
        }
        guard let image = try? await imageFromBlobStore(key: key, maxPixelSize: maxPixelSize) else {
            return nil
        }
        // 走同步方法写回内存缓存：`NSLock` 不能在 async 上下文直接加解锁
        // （与本文件其它临界区同一条约定）。
        acceptFromCache(image, forKey: key)
        return image
    }

    /// 把**本地缓存**解出的位图写回内存缓存。
    ///
    /// 不复用 `accept(_:forKey:generation:)`：那个入口是为「网络任务回来时判断
    /// 这次请求是否已被作废」而存在的，需要调用方先持有代次；这里没有在途任务，
    /// 代次只在临界区内读一次即可，避免把 `cacheGeneration` 暴露到 async 上下文。
    private func acceptFromCache(_ image: PlatformImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        memoryCache.setObject(image, forKey: key as NSString, cost: Self.memoryCost(of: image))
    }

    /// 解码一个本地缓存文件。**不查缓存键、不出网**。
    ///
    /// 与 `cachedFileURL` 配对：查键只回答「字节在不在」，真正的解码留到这里按需做，
    /// 于是墙可以边解边铺，而不是等一整批。
    public func decodeCachedFile(_ url: URL, maxPixelSize: Int) async -> PlatformImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        // 走 `decoder`（专用队列 + 并发上限），理由同 `imageFromBlobStore`。
        return try? await decoder.decode(data, maxPixelSize: maxPixelSize)
    }

    // MARK: - 按条目复原缓存（登录页海报墙的**主**来源）

    /// 服务器上下文与认证头对应的 v2 缓存身份。
    ///
    /// 调用方（登录页）需要在**没有 token** 的时候复原历史图片的缓存键，而键里含
    /// 这个身份。会话还在时把它记下来，登录页就能接着用——token 被删不影响已经
    /// 落到磁盘上的字节。
    public static func cacheIdentity(url: URL, authHeader: String?, cacheScope: String? = nil) -> String {
        ImageCacheKey.cacheIdentity(for: url, authHeader: authHeader, cacheScope: cacheScope)
    }

    /// 这条 URL 的字节在本地缓存里吗？**只查文件**：不读内容、不解码、不出网。
    ///
    /// - Parameter maxPixelSize: 必须与当初存进去的那一档一致——它是缓存键的一部分
    ///   （见 `requestKey`）。调用方按 `LoginWallStyle` 的阶梯逐个试。
    /// - Returns: 命中的缓存文件，可以直接交给 `decodeCachedFile`。
    public func cachedFileURL(url: URL, authHeader: String?, cacheScope: String? = nil, maxPixelSize: Int) -> URL? {
        let key = requestKey(url: url, authHeader: authHeader, cacheScope: cacheScope, maxPixelSize: maxPixelSize)
        return blobStore.fileURL(forKey: key)
    }

    /// 同上，但用**已经记下来的**缓存身份而不是当前认证头。
    ///
    /// 登录页用这一条：那一刻 token 已经没了，身份只能用会话还在时记下的那一个
    /// （见 `cacheIdentity(url:authHeader:cacheScope:)`）。两条入口共用 `requestKey`，所以算出的键
    /// 与当初存进去的完全一致。
    public func cachedFileURL(url: URL, cacheIdentity: String, cacheScope: String? = nil, maxPixelSize: Int) -> URL? {
        guard cacheIdentity.hasPrefix(ImageCacheKey.scopePrefix(for: url, cacheScope: cacheScope)) else { return nil }
        let key = requestKey(url: url, identity: cacheIdentity, maxPixelSize: maxPixelSize)
        return blobStore.fileURL(forKey: key)
    }

    /// 外部信号确认该 URL 对应宿主已可达（例如媒体 API 刷新成功、或用户手动刷新）：
    /// 立即复位该 host 的图片熔断器，并唤醒正在等待恢复的失败图片视图重试。
    public func markHostReachable(_ url: URL) {
        breaker.resetHost(for: url)
        notifyHostRecovered(for: url)
    }

    /// 该 URL 对应宿主当前的恢复代次。调用方在发起网络加载前采样一次，失败后传给
    /// `waitForHostRecovery(for:after:)`，避免「加载失败前宿主刚刚恢复」的竞态漏唤醒。
    public func hostRecoveryEpoch(for url: URL) -> UInt64 {
        guard let host = ImageHostFailureBreaker.hostKey(for: url) else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return hostRecoveryEpochs[host] ?? 0
    }

    /// 等待该 URL 对应宿主推进到比 `epoch` 更高的恢复代次。
    /// - Returns: `true` 表示宿主已恢复可重试；`false` 表示无宿主或任务被取消。
    public func waitForHostRecovery(for url: URL, after epoch: UInt64) async -> Bool {
        guard let host = ImageHostFailureBreaker.hostKey(for: url) else { return false }
        let waiterID = UUID()
        let slot = RecoveryWaiterSlot()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let immediateResult: Bool? = registerRecoveryWaiter(
                    host: host, waiterID: waiterID, after: epoch, slot: slot, continuation: continuation)
                if let immediateResult {
                    continuation.resume(returning: immediateResult)
                }
            }
        } onCancel: {
            let continuation = cancelRecoveryWaiter(host: host, waiterID: waiterID, slot: slot)
            continuation?.resume(returning: false)
        }
    }

    private func registerRecoveryWaiter(
        host: String,
        waiterID: UUID,
        after epoch: UInt64,
        slot: RecoveryWaiterSlot,
        continuation: CheckedContinuation<Bool, Never>
    ) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        if slot.settled {
            return false
        }
        if (hostRecoveryEpochs[host] ?? 0) > epoch {
            slot.settled = true
            return true
        }
        slot.continuation = continuation
        hostRecoveryWaiters[host, default: [:]][waiterID] = slot
        return nil
    }

    private func cancelRecoveryWaiter(
        host: String,
        waiterID: UUID,
        slot: RecoveryWaiterSlot
    ) -> CheckedContinuation<Bool, Never>? {
        lock.lock()
        defer { lock.unlock() }
        guard !slot.settled else { return nil }
        slot.settled = true
        let cont = slot.continuation
        slot.continuation = nil
        if hostRecoveryWaiters[host]?.removeValue(forKey: waiterID) != nil,
           hostRecoveryWaiters[host]?.isEmpty == true {
            hostRecoveryWaiters.removeValue(forKey: host)
        }
        return cont
    }

    private func notifyHostRecovered(for url: URL) {
        guard let host = ImageHostFailureBreaker.hostKey(for: url) else { return }
        let waiters = advanceRecoveryEpochAndDrainWaiters(for: host)
        waiters.forEach { $0.resume(returning: true) }
    }

    private func advanceRecoveryEpochAndDrainWaiters(for host: String) -> [CheckedContinuation<Bool, Never>] {
        lock.lock()
        defer { lock.unlock() }
        hostRecoveryEpochs[host, default: 0] &+= 1
        guard let slots = hostRecoveryWaiters.removeValue(forKey: host) else { return [] }
        var continuations: [CheckedContinuation<Bool, Never>] = []
        continuations.reserveCapacity(slots.count)
        for slot in slots.values {
            guard !slot.settled else { continue }
            slot.settled = true
            if let cont = slot.continuation {
                slot.continuation = nil
                continuations.append(cont)
            }
        }
        return continuations
    }

    /// 申请熔断闸门许可：冷却期内立刻抛 `OpenCircuit`；半开态已有探针在途时等待探针出结论再重判，
    /// 避免同屏并发图片被瞬时误杀成永久占位。
    private func acquireBreakerPermit(for url: URL) async throws -> ImageHostFailureBreaker.Admission {
        while true {
            try Task.checkCancellation()
            switch breaker.admitRequest(for: url) {
            case .allowed:
                return .allowed
            case .probe:
                return .probe
            case .openCircuit:
                Self.logger.info("图片宿主熔断：跳过网络请求", fields: [
                    "url": .string(url.absoluteString),
                    "host": .string(url.host ?? ""),
                ], throttle: Self.failureThrottle)
                throw ImageHostFailureBreaker.OpenCircuit(host: url.host ?? url.absoluteString)
            case .waitForProbe:
                await breaker.waitForProbeResolution(for: url)
            }
        }
    }

    /// 加载一张图。返回 `nil` = 真正失败（下次可重试）。
    ///
    /// 同一 URL 的并发调用共享同一个网络任务（列表滚动反复出现同一张图时不重复拉）；
    /// 共享任务在**最后一个订阅者离开**时被取消（视图消失 / 换 URL / clearCache），
    /// 调用方被取消会抛 `CancellationError`——不要把取消当成失败。
    public func load(_ url: URL, authHeader: String?, cacheScope: String? = nil, maxPixelSize: Int? = nil) async throws -> PlatformImage? {
        let key = requestKey(url: url, authHeader: authHeader, cacheScope: cacheScope, maxPixelSize: maxPixelSize)
        if let cached = cachedImage(forKey: key) {
            return cached
        }
        let subscriptionID = UUID()
        let task = startOrJoin(key: key, subscriptionID: subscriptionID) { requestID, generation in
            Task<PlatformImage?, Error> { [weak self] in
                // 不管成败都要从 inFlight 摘掉，否则失败的 URL 会永远卡在「进行中」。
                defer { self?.finishInFlight(key: key, requestID: requestID) }
                guard let self else { return nil }
                // ① **先读磁盘**：命中就直接用，**发起网络之前**。
                //
                // 这里曾经把兜底写在 `catch` 里（网络失败再读磁盘），后果是断网时
                // **每张图都要先等网络超时**——实测每次 `-1005 连接中断` 约 7 秒，
                // 首页十几张图就是十几秒起步，用户直接问「为什么离线加载要这么久」。
                // 缓存就在本地，没有任何理由让网络先跑一趟。
                //
                // 与 `URLCache` 的 `.returnCacheDataElseLoad` 语义一致（缓存优先、
                // 不回源校验），所以这不是把「新鲜度」换成了「速度」；额外还做了
                // 后台刷新（见 `revalidateIfStale`），比原来更不容易陈旧。
                if let image = try await self.imageFromBlobStore(key: key, maxPixelSize: maxPixelSize) {
                    _ = self.accept(image, forKey: key, generation: generation)
                    self.revalidateIfStale(
                        url: url, authHeader: authHeader, cacheScope: cacheScope, cacheKey: key, maxPixelSize: maxPixelSize)
                    return image
                }

                // ② **熔断闸门**：严格放在「磁盘之后、网络之前」。
                //
                // 宿主连续失败到阈值之后，这里**立刻失败**而不是让每张图各自等一次
                // 15 秒超时——那正是「服务器掉线 → 一墙海报排队超时」的成因。
                // 冷却到期后仅放行一条半开探针，同一拍并发进来的其余请求会等待该探针出结论
                // 再重判（探针成功即放行，失败则一起短路），不再把同屏其他卡片误杀。
                let admission = try await self.acquireBreakerPermit(for: url)

                let request = self.makeRequest(url, authHeader: authHeader, cacheScope: cacheScope)
                do {
                    let image = try await self.fetch(
                        request, cacheKey: key, maxPixelSize: maxPixelSize, isProbe: admission == .probe)
                    try Task.checkCancellation()
                    guard self.accept(image, forKey: key, generation: generation) else {
                        self.cache.removeCachedResponse(for: request)
                        throw CancellationError()
                    }
                    return image
                } catch where CancellationClassifier.isCancellation(error) {
                    // ⚠️ 判据必须用分类器，不能写 `catch is CancellationError`：
                    // `URLSession` 取消抛的是 `URLError(.cancelled)`（-999），
                    // **不是** `CancellationError`。早先那样写会让快速滚动时的
                    // 正常取消掉进下面的通用 catch、被记成「图片加载失败」warning，
                    // 把真正的故障淹掉（`ImagePipelineTests` 有回归用例）。
                    throw CancellationError()
                } catch {
                    // **离线兜底**：网络失败时读自有的字节缓存。
                    //
                    // 这一条是用户可见功能的关键——「断网重启后海报还在」。不能只靠
                    // `URLCache`：实测它跨实例（= 重启）读不回来，条目在库里也白搭。
                    // 字节缓存由我们写、我们读，键又与服务器地址无关，所以离线必命中。
                    if let data = self.blobStore.data(forKey: key),
                       let cached = try? await self.decoder.decode(data, maxPixelSize: maxPixelSize),
                       self.isCurrentGeneration(generation) {
                        Self.logger.info("图片走离线缓存", fields: [
                            "url": .string(url.absoluteString),
                            "bytes": .integer(Int64(data.count)),
                        ], throttle: Self.failureThrottle)
                        _ = self.accept(cached, forKey: key, generation: generation)
                        return cached
                    }
                    Self.logger.warning("图片加载失败", fields: [
                        "url": .string(url.absoluteString),
                        "error": .string("\(error)"),
                    ], throttle: Self.failureThrottle)
                    if !self.isCurrentGeneration(generation) {
                        self.cache.removeCachedResponse(for: request)
                    }
                    throw error
                }
            }
        }
        // 正常路径也要注销订阅；取消路径靠 onCancel 注销（leave 幂等）。
        defer { leave(key: key, subscriptionID: subscriptionID) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            leave(key: key, subscriptionID: subscriptionID)
        }
    }

    // MARK: - 磁盘字节缓存（离线/冷启动的主路径）

    /// 从字节缓存取图并解码。nil = 没有这条或确实解不出（两种都该走网络）。
    ///
    /// 解码**必须**走 `decoder`（专用队列 + 并发上限），理由同 `fetch` 里的长注释：
    /// 就地同步解码会占住协作线程池的线程，海报墙并发十几张就能拖慢全进程。
    ///
    /// **取消与真失败必须分开**（这里踩过一次）：`ImageDecoder.decode` 在**排队期间
    /// 被取消**时抛 `CancellationError`（视图滚走 / 代次作废，快速滚动时是常态），
    /// 而字节确实解不出位图时返回 `nil`。用 `try?` 会把两者都收敛成 `nil`，
    /// 于是「取消」被当成「坏数据」→ **把完好的缓存删掉**，缓存越用越少。
    /// 所以：取消原样上抛（交给外层当作取消处理），只有真 `nil` 才丢弃。
    private func imageFromBlobStore(key: String, maxPixelSize: Int?) async throws -> PlatformImage? {
        guard let data = blobStore.data(forKey: key) else { return nil }
        guard let image = try await decoder.decode(data, maxPixelSize: maxPixelSize) else {
            // 真失败（截断 / 格式变化）：删掉它，免得每次启动都白读一遍坏数据。
            Self.logger.warning("磁盘图片解码失败，已丢弃", fields: [
                "key": .string(key.suffix(48).description),
                "bytes": .integer(Int64(data.count)),
            ], throttle: Self.failureThrottle)
            blobStore.remove(forKey: key)
            return nil
        }
        return image
    }

    /// 后台刷新：磁盘命中后，若这条已经旧了就悄悄回源一次。
    ///
    /// 为什么需要它：磁盘优先意味着「有就不问网络」。图片 URL 里通常带 `tag`
    /// （服务端换图 → URL 变 → 键变），所以多数情况不会陈旧；但**没有 tag 的 URL**
    /// 就永远不会更新。加一层按时间的后台校验，把「可能陈旧」压到可接受范围。
    ///
    /// 三道闸门，防住「几百张海报同时回源」：
    /// 1. **新鲜度阈值**（默认 7 天）：刚下载的不刷。用 `creationDate`（下载时间），
    ///    不是 mtime——后者读取时会被刷新成「刚刚」。
    /// 2. **同键去重**：同一张图在途刷新中就不再排第二个。
    /// 3. **并发上限**（默认 4）：超出就跳过这次刷新（下次启动/再次出现还有机会）。
    ///    宁可少刷一次，也不要在用户翻页时突然打出上百个请求。
    private func revalidateIfStale(
        url: URL,
        authHeader: String?,
        cacheScope: String?,
        cacheKey: String,
        maxPixelSize: Int?
    ) {
        guard let downloadedAt = blobStore.downloadedAt(forKey: cacheKey) else {
            // 取不到下载时间（条目已被淘汰 / 属性读不出）：当作陈旧，但不主动刷——
            // 下一次真正需要它时还有机会。这里保守跳过，避免读不到就狂刷。
            return
        }
        guard Date().timeIntervalSince(downloadedAt) >= Self.blobStalenessThreshold else { return }

        guard beginRevalidation(cacheKey: cacheKey) else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.endRevalidation(cacheKey: cacheKey) }
            // 熔断打开时后台刷新也一并让路：它本就可以跳过，既不该在宿主故障时排队领超时，
            // 也不该抢占可见缺失卡片的半开探针位。
            guard !self.breaker.isOpen(for: url) else { return }
            // 刷新失败（离线）完全静默：图已经在屏幕上，这不是错误。
            // 也别用它替换内存缓存——那会让用户眼前的图突然跳变。
            var request = self.makeRequest(url, authHeader: authHeader, cacheScope: cacheScope)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            _ = try? await self.fetch(request, cacheKey: cacheKey, maxPixelSize: maxPixelSize)
        }
    }

    // MARK: - 锁保护（NSLock 不能在 async 上下文直接调，临界区收进同步方法）

    /// 请求去重 / 内存缓存 / **磁盘字节缓存**共用的 key。
    ///
    /// 两处讲究：
    ///
    /// 1. **URL 部分走规范化**（`ImageCacheKey.canonicalURL`）：抹掉服务器地址。
    ///    否则同一张图在局域网与 Tailscale 下是不同的 key，字节缓存各存一份、
    ///    换地址后还要重下——这正是本次要修的。媒体服务器图片一律能规范化；
    ///    公开图床（`image.tmdb.org` 等）返回 nil，退回原始 URL（它们只有一条地址）。
    /// 2. **认证头只留稳定哈希**：它可能出现在 SwiftUI 的 view identity 与诊断输出里，
    ///    且用 `String.hashValue` 会**每进程随机化**——那会让磁盘字节缓存每次启动全部
    ///    失效。媒体图使用服务器上下文 + DeviceId + UserId；缺少 UserId 时退到 token 哈希，
    ///    跨进程稳定，且不随 App 版本变化（版本号曾在里面，见该方法的说明）。
    private func requestKey(url: URL, authHeader: String?, cacheScope: String?, maxPixelSize: Int?) -> String {
        requestKey(url: url, identity: ImageCacheKey.isMediaServerImage(url)
                   ? Self.cacheIdentity(url: url, authHeader: authHeader, cacheScope: cacheScope)
                   : ImageCacheKey.authIdentity(authHeader), maxPixelSize: maxPixelSize)
    }

    /// 同上，但身份**已经算好**（见 `cachedFileURL(url:cacheIdentity:maxPixelSize:)`）。
    ///
    /// 两条入口共用这一份实现是必须的：`_auth` 同时出现在规范化 URL 的查询里和键的
    /// 中段，两处必须来自同一个身份，否则「按身份查缓存」与「按请求存缓存」会各自
    /// 算出一个键、永远互相看不见。
    private func requestKey(url: URL, identity: String, maxPixelSize: Int?) -> String {
        let canonical = ImageCacheKey.canonicalURL(for: url, identity: identity)?.absoluteString
            ?? url.absoluteString
        return canonical + "\u{0}" + identity + "\u{0}" + "\(maxPixelSize ?? 0)"
    }

    /// 认领一次后台刷新（同键去重 + 并发上限）。false = 这次不刷。
    ///
    /// 收成同步方法是因为 `NSLock` 不能在 async 上下文直接加解锁
    /// （Swift 6 对此有专门的编译错误，本文件既有约定）。
    private func beginRevalidation(cacheKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !revalidatingKeys.contains(cacheKey) else { return false }
        guard revalidatingKeys.count < Self.maxConcurrentRevalidations else { return false }
        revalidatingKeys.insert(cacheKey)
        return true
    }

    private func endRevalidation(cacheKey: String) {
        lock.lock()
        revalidatingKeys.remove(cacheKey)
        lock.unlock()
    }

    private func cachedImage(forKey key: String) -> PlatformImage? {
        lock.lock()
        defer { lock.unlock() }
        return memoryCache.object(forKey: key as NSString)
    }

    private func accept(_ image: PlatformImage?, forKey key: String, generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard cacheGeneration == generation else { return false }
        if let image {
            memoryCache.setObject(image, forKey: key as NSString, cost: Self.memoryCost(of: image))
        }
        return true
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cacheGeneration == generation
    }

    private func startOrJoin(
        key: String,
        subscriptionID: UUID,
        make: (UUID, UInt64) -> Task<PlatformImage?, Error>
    )
        -> Task<PlatformImage?, Error> {
        lock.lock()
        defer { lock.unlock() }
        if var existing = inFlight[key] {
            existing.subscribers.insert(subscriptionID)
            inFlight[key] = existing
            return existing.task
        }
        let requestID = UUID()
        let task = make(requestID, cacheGeneration)
        inFlight[key] = InFlightRequest(id: requestID, task: task, subscribers: [subscriptionID])
        return task
    }

    /// 注销一个订阅者；最后一个订阅者离开时取消底层任务（否则滚动经过的
    /// 海报也会把整张图下载完并解码完，白烧带宽和 CPU）。
    /// 幂等：同一个 subscriptionID 只注销一次（正常路径的 defer 与取消路径的 onCancel 都会调）。
    private func leave(key: String, subscriptionID: UUID) {
        var taskToCancel: Task<PlatformImage?, Error>?
        lock.lock()
        if var entry = inFlight[key] {
            entry.subscribers.remove(subscriptionID)
            if entry.subscribers.isEmpty {
                inFlight[key] = nil
                taskToCancel = entry.task
            } else {
                inFlight[key] = entry
            }
        }
        lock.unlock()
        taskToCancel?.cancel()
    }

    private func finishInFlight(key: String, requestID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if inFlight[key]?.id == requestID {
            inFlight[key] = nil
        }
    }

    private struct InFlightRequest {
        let id: UUID
        let task: Task<PlatformImage?, Error>
        /// 当前等待这个请求的订阅者（并发调用同一 URL 的视图）。
        var subscribers: Set<UUID>
    }

    private func makeRequest(_ url: URL, authHeader: String?, cacheScope: String?) -> URLRequest {
        // 协议由连接时选择的 HTTP/HTTPS 决定(url 来自服务器 baseURL),这里不去 inline 改 url 的 scheme,
        // 避免「画面走 http、图片被强转 https」的不一致。
        let targetURL = url
        var request = URLRequest(url: targetURL)
        request.cachePolicy = .returnCacheDataElseLoad
        if let host = targetURL.host, let referer = Self.bangumiReferer(forHost: host) {
            // bgm 图床按浏览器 UA + Referer 防盗链；其它图源（含自家 Jellyfin）用项目统一 UA，
            // 别把假 UA 无条件下发给所有图片请求（与服务端指纹约定不一致，也容易被当爬虫）。
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)",
                forHTTPHeaderField: "User-Agent"
            )
            request.setValue(referer, forHTTPHeaderField: "Referer")
        } else {
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        return ImageCacheKey.scopedRequest(request, cacheScope: cacheScope)
    }

    /// Bangumi 图床的 Referer：官方 `lain.bgm.tv` 与**任意镜像** `lain.<root>` 都成立。
    ///
    /// 判据只认图床形态（`lain.` 前缀）与官方主站域：镜像模式下 host 变成
    /// `lain.bangumi.lat`，若还按老写法 `host.contains("bgm.tv")` 判，就**不再发**
    /// Referer——镜像若沿用了官方防盗链策略会直接 403，整面海报裂成占位块。
    /// 反过来，主站域按「去掉 `lain.` 的那一段」推：`lain.bangumi.lat` → `https://bangumi.lat/`。
    ///
    /// 返回值同时是「要不要用浏览器 UA」的开关（nil = 非 Bangumi 图源）。
    static func bangumiReferer(forHost host: String) -> String? {
        let lowered = host.lowercased()
        if lowered.hasPrefix("lain.") {
            let root = String(lowered.dropFirst("lain.".count))
            if !root.isEmpty { return "https://\(root)/" }
        }
        if lowered == "bgm.tv" || lowered.hasSuffix(".bgm.tv") { return "https://bgm.tv/" }
        return nil
    }

    private func fetch(
        _ request: URLRequest,
        cacheKey: String,
        maxPixelSize: Int? = nil,
        isProbe: Bool = false
    ) async throws -> PlatformImage? {
        // 最后一个订阅者离开（视图消失 / 换 URL）或 clearCache 会取消底层任务，
        // 从这里抛 CancellationError，由调用方区分处理，别当成真正的失败。
        let data: Data
        let response: URLResponse
        var usedURLCache = false
        do {
            if request.cachePolicy != .reloadIgnoringLocalCacheData,
               let cached = cache.cachedResponse(for: request) {
                usedURLCache = true
                (data, response) = (cached.data, cached.response)
            } else {
                (data, response) = try await session.data(for: request)
            }
        } catch {
            // 只有**真正的网络失败**才记账：取消（`URLError.cancelled` / 任务取消）
            // 是视图走掉的常态，把它算成宿主故障会让正常滚动把服务器误判成下线。
            if let url = request.url, CancellationClassifier.isCancellation(error) {
                // 半开探针被取消 = 这次没有结论：释放探针位，否则该 host 会永久
                // 卡在「冷却已过、但探针在途」上，之后所有请求都被拒。
                breaker.releaseProbe(for: url)
            } else if let url = request.url {
                breaker.recordFailure(for: url)
            }
            throw error
        }
        // 宿主**应答了**：哪怕是非 200、哪怕字节解不出位图，也说明主机是活的，
        // 必须复位连续失败计数——否则一次网络抖动之后要等满整个冷却窗口才恢复。
        // 若命中的是本地 URLCache 且本次拿了探针位，仅归还探针位而不误报网络恢复。
        if let url = request.url {
            if usedURLCache {
                if isProbe {
                    breaker.releaseProbe(for: url)
                }
            } else if breaker.recordSuccess(for: url) {
                notifyHostRecovered(for: url)
            }
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            Self.logger.warning("图片请求失败：无 HTTP 响应", fields: [
                "url": .string(request.url?.absoluteString ?? "")
            ], throttle: Self.failureThrottle)
            return nil
        }
        guard httpResponse.statusCode == 200 else {
            Self.logger.warning("图片请求返回非 200", fields: [
                "url": .string(request.url?.absoluteString ?? ""),
                "status": .integer(Int64(httpResponse.statusCode)),
            ], throttle: Self.failureThrottle)
            return nil
        }
        // 在 URLSession 的协程线程池上立即解码：`PlatformImage(data:)` 是懒解码，
        // 真正的位图解码会拖到主线程首次绘制时才发生——海报墙快速滚动时每张新图
        // 都在主线程解码、掉帧。这里用 ImageIO 强制解码成位图，主线程首绘不再解码。
        //
        // ⚠️ 解码**必须走 `ImageDecoder`**（专用队列 + 并发上限），不能就地同步调：
        // 立即解码一张 50–200ms，在这里直接做会占住 Swift 协作线程池的线程，
        // 而协作池线程数≈活跃核数——海报墙并发十几张就能把全进程的 async 工作拖慢。
        // `Task.detached` 解决不了（它同样跑在协作池上），只有专用队列才行。
        guard let image = try await decoder.decode(data, maxPixelSize: maxPixelSize) else {
            Self.logger.warning("图片解码失败", fields: [
                "url": .string(request.url?.absoluteString ?? ""),
                "data_len": .integer(Int64(data.count)),
            ], throttle: Self.failureThrottle)
            return nil
        }
        // 存**编码后的字节**（JPEG/PNG 原样）：离线时自己解码就能出图，
        // 不必依赖 URLCache 的可读性（见 `ImageBlobStore`）。
        cache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
        blobStore.store(data, forKey: cacheKey)
        return image
    }

    /// 位图近似内存占用（字节）。NSCache 用 cost 做总上限淘汰。
    private static func memoryCost(of image: PlatformImage) -> Int {
        #if canImport(UIKit)
        let cg = image.cgImage
        #else
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let cg else { return 0 }
        return cg.bytesPerRow * cg.height
    }
}

// MARK: - 注入点

private struct ImagePipelineKey: EnvironmentKey {
    static let defaultValue = ImagePipeline.shared
}

public extension EnvironmentValues {
    /// 图片管道，供 `RemoteImage` / `MediaArtwork` 取用。
    ///
    /// 存在的理由是**可测性**：这两个类型此前硬编码 `ImagePipeline.shared`，
    /// 于是包内最复杂的组件（去重、订阅计数、代次作废、缓存淘汰）一个用例都写不了 ——
    /// 测试没法替换缓存/会话，也没法为自己的用法写回归。有了注入点，
    /// 测试可以塞一个挂了 `MockURLProtocol` 的实例进来。
    ///
    /// 装配侧不必改：默认值就是 `.shared`，14 个调用点零改动即拿到生产行为。
    var imagePipeline: ImagePipeline {
        get { self[ImagePipelineKey.self] }
        set { self[ImagePipelineKey.self] = newValue }
    }
}
