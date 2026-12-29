import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import AppDesignKit

/// `ImagePipeline` × `ImageHostFailureBreaker` 的接线回归。
///
/// 三条必须同时成立的结论，缺一条都会变成用户可见的故障：
/// 1. 熔断打开时**立刻失败**，不再发请求（否则一墙海报排队等 15 秒超时）；
/// 2. 内存命中 / 磁盘字节命中**不受熔断影响**（离线出图是本项目的主路径）；
/// 3. 成功会复位（否则一次网络抖动之后要等满整个冷却窗口才恢复）。
final class ImagePipelineBreakerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        BreakerProbeProtocol.mode = .ok
        BreakerProbeProtocol.requests = []
        BreakerProbeProtocol.gate = nil
    }

    private func makePipeline(
        breaker: ImageHostFailureBreaker
    ) throws -> (ImagePipeline, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Breaker-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let pipeline = ImagePipeline(
            cacheDirectory: dir,
            protocolClasses: [BreakerProbeProtocol.self],
            breaker: breaker
        )
        return (pipeline, dir)
    }

    private func url(_ path: String, host: String = "media.example.com") -> URL {
        URL(string: "https://\(host)/Items/\(path)/Images/Primary?maxWidth=400")!
    }

    /// 熔断打开后：请求**不出网**，直接抛 `OpenCircuit`。
    func testOpenCircuitFailsFastWithoutNetwork() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        BreakerProbeProtocol.mode = .timeout
        do {
            _ = try await pipeline.load(url("a"), authHeader: nil)
            XCTFail("网络失败的图不该成功返回")
        } catch is ImageHostFailureBreaker.OpenCircuit {
            XCTFail("第一次失败时熔断还没打开，应当抛出网络错误")
        } catch {
            // 期望：真实网络错误原样上抛。
        }
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 1)

        do {
            _ = try await pipeline.load(url("b"), authHeader: nil)
            XCTFail("熔断打开时不该成功")
        } catch is ImageHostFailureBreaker.OpenCircuit {
            // 期望路径。
        }
        XCTAssertEqual(
            BreakerProbeProtocol.requests.count, 1,
            "熔断打开后必须一个请求都不发，否则就是「一墙海报各等一次超时」")
    }

    /// 内存命中在熔断闸门**之前**：图已经解码在手上，凭什么叫它失败。
    func testMemoryHitIgnoresOpenCircuit() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        let cachedURL = url("cached")
        let loaded = try await pipeline.load(cachedURL, authHeader: nil)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 1)

        // 换成坏网络，用同 host 的另一张图把熔断打开。
        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(url("broken"), authHeader: nil)
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 2)

        // 已经解码在内存里的那张必须照常返回，且不产生新请求。
        let again = try await pipeline.load(cachedURL, authHeader: nil)
        XCTAssertNotNil(again, "内存命中不该受熔断影响")
        XCTAssertEqual(
            BreakerProbeProtocol.requests.count, 2,
            "内存命中连熔断检查都不该走到网络")
    }

    /// 磁盘字节命中在熔断闸门**之前**：这是「断网重启后海报还在」的主路径。
    func testBlobHitIgnoresOpenCircuit() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        let cachedURL = url("cached")
        let primed = try await pipeline.load(cachedURL, authHeader: nil)
        XCTAssertNotNil(primed)

        // 只清内存：字节还在磁盘上。
        pipeline.clearMemoryCache()

        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(url("broken"), authHeader: nil)
        let requestCountAfterTrip = BreakerProbeProtocol.requests.count

        let offline = try await pipeline.load(cachedURL, authHeader: nil)
        XCTAssertNotNil(offline, "磁盘命中必须照常出图——离线可用性不能被熔断吃掉")
        XCTAssertEqual(
            BreakerProbeProtocol.requests.count, requestCountAfterTrip,
            "磁盘命中同样不该产生网络请求")
    }

    /// 成功会复位连续失败计数：好一张就能把计数清零，不必等冷却。
    func testSuccessfulResponseResetsFailureCount() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 2, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(url("fail-1"), authHeader: nil)
        XCTAssertEqual(breaker.snapshot(for: url("x")).consecutiveFailures, 1)

        BreakerProbeProtocol.mode = .ok
        let recovered = try await pipeline.load(url("ok"), authHeader: nil)
        XCTAssertNotNil(recovered)
        XCTAssertEqual(
            breaker.snapshot(for: url("x")).consecutiveFailures, 0,
            "宿主应答成功就要复位计数，否则偶发失败会攒成一次误熔断")
        XCTAssertFalse(breaker.snapshot(for: url("x")).isOpen)

        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(url("fail-2"), authHeader: nil)
        XCTAssertEqual(breaker.snapshot(for: url("x")).consecutiveFailures, 1)
        XCTAssertTrue(
            breaker.shouldAllowRequest(for: url("probe"), at: Date()),
            "复位之后计数从 1 重新开始，不该已经熔断")
    }

    /// 非 200 不该算 host 故障：主机是活的，只是这张图没有。
    func testHTTPErrorDoesNotTripCircuit() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        BreakerProbeProtocol.mode = .notFound
        _ = try await pipeline.load(url("missing"), authHeader: nil)

        XCTAssertFalse(
            breaker.snapshot(for: url("missing")).isOpen,
            "404 说明 host 正常，熔断不该被一张缺失的图打开")
        XCTAssertTrue(breaker.shouldAllowRequest(for: url("other")))
    }

    /// 取消不算失败：滚动带走的请求不能把服务器误判成下线。
    func testCancellationDoesNotTripCircuit() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        BreakerProbeProtocol.mode = .cancelled
        _ = try? await pipeline.load(url("cancelled"), authHeader: nil)

        XCTAssertFalse(
            breaker.snapshot(for: url("cancelled")).isOpen,
            "取消是滚动时的常态，记成故障会让正常浏览把服务器打黑")
        XCTAssertEqual(breaker.snapshot(for: url("cancelled")).consecutiveFailures, 0)
    }

    /// 半开态并发请求不该被误杀：冷却到期后多个未缓存图片同时到达，应仅放行 1 个探针，
    /// 探针成功后同拍并发的其余请求自动放行并全部成功，而不是立刻抛 `OpenCircuit`。
    func testHalfOpenConcurrentRequestsWaitForProbeAndSucceed() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 0)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(url("trip"), authHeader: nil)
        XCTAssertTrue(breaker.isOpen(for: url("trip")))
        BreakerProbeProtocol.requests = []

        // 切回正常网络，但卡住第一条探针，制造「多张未缓存卡在同一拍进入半开态」。
        let gate = FirstRequestGate()
        BreakerProbeProtocol.mode = .ok
        BreakerProbeProtocol.gate = gate

        let probeURL = url("probe-1")
        let waiter2URL = url("waiter-2")
        let waiter3URL = url("waiter-3")
        let first = Task { try await pipeline.load(probeURL, authHeader: nil) }
        await gate.waitUntilEntered()
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 1, "半开态在探针结束前只能放出 1 条网络请求")

        let second = Task { try await pipeline.load(waiter2URL, authHeader: nil) }
        let third = Task { try await pipeline.load(waiter3URL, authHeader: nil) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 1, "等待中的并发请求在探针完成前不该打到网络")

        gate.release()
        let img1 = try await first.value
        let img2 = try await second.value
        let img3 = try await third.value
        XCTAssertNotNil(img1)
        XCTAssertNotNil(img2, "探针成功后，同拍等待的其他图片必须顺利拉取，而不是变成永久占位")
        XCTAssertNotNil(img3)
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 3)
        XCTAssertFalse(breaker.isOpen(for: probeURL))
    }

    /// 半开探针失败时，并发等待的请求应立刻短路抛 `OpenCircuit`，不产生额外网络请求。
    func testHalfOpenConcurrentRequestsFailFastWhenProbeFails() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 0.05)
        let (pipeline, _) = try makePipeline(breaker: breaker)

        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(url("trip"), authHeader: nil)
        try await Task.sleep(for: .milliseconds(70))
        BreakerProbeProtocol.requests = []

        let gate = FirstRequestGate()
        BreakerProbeProtocol.gate = gate
        let probeURL = url("probe-fail")
        let waiterURL = url("waiter-fail")
        let probe = Task { try await pipeline.load(probeURL, authHeader: nil) }
        await gate.waitUntilEntered()

        let waiter = Task { try await pipeline.load(waiterURL, authHeader: nil) }
        try await Task.sleep(for: .milliseconds(20))
        gate.release()

        do {
            _ = try await probe.value
            XCTFail("失败探针不该返回成功")
        } catch is ImageHostFailureBreaker.OpenCircuit {
            XCTFail("探针本身应抛出真实网络错误")
        } catch {}

        do {
            _ = try await waiter.value
            XCTFail("探针失败后等待者应立即短路")
        } catch is ImageHostFailureBreaker.OpenCircuit {
            // 期望路径。
        }
        XCTAssertEqual(BreakerProbeProtocol.requests.count, 1, "探针失败后等待者绝不该再发网络请求")
    }

    /// 外部确认宿主可达（如媒体 API 刷新成功）应立即复位熔断并唤醒此前失败的视图。
    func testMarkHostReachableResetsOpenCircuitAndWakesRecoveryWaiters() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)
        let target = url("cold-start-blocked")
        let epochBefore = pipeline.hostRecoveryEpoch(for: target)

        BreakerProbeProtocol.mode = .timeout
        _ = try? await pipeline.load(target, authHeader: nil)
        XCTAssertTrue(breaker.isOpen(for: target))

        let waiter = Task {
            await pipeline.waitForHostRecovery(for: target, after: epochBefore)
        }
        await Task.yield()

        BreakerProbeProtocol.mode = .ok
        pipeline.markHostReachable(URL(string: "https://media.example.com")!)

        let recovered = await waiter.value
        XCTAssertTrue(recovered, "宿主被标记可达后必须唤醒等待重试的失败视图")
        XCTAssertFalse(breaker.isOpen(for: target), "熔断器应立即复位，不必干等 600s 冷却")

        // 竞态保护：若调用方在 `markHostReachable` 之后才以旧 epoch 进入等待，也必须立刻返回 true。
        let immediate = await pipeline.waitForHostRecovery(for: target, after: epochBefore)
        XCTAssertTrue(immediate)

        let retried = try await pipeline.load(target, authHeader: nil)
        XCTAssertNotNil(retried)
    }

    /// 视图离屏取消等待恢复时应立即返回 false，避免残留挂起任务。
    func testWaitForHostRecoveryReturnsFalseOnCancellation() async throws {
        let breaker = ImageHostFailureBreaker(failureThreshold: 1, cooldown: 600)
        let (pipeline, _) = try makePipeline(breaker: breaker)
        let target = url("leaving-view")
        let epoch = pipeline.hostRecoveryEpoch(for: target)

        let waiter = Task {
            await pipeline.waitForHostRecovery(for: target, after: epoch)
        }
        await Task.yield()
        waiter.cancel()
        let result = await waiter.value
        XCTAssertFalse(result)
    }
}

// MARK: - 可控网络

/// 仅卡住第一条进入的网络请求，用来确定性地构造半开探针并发到达场景。
final class FirstRequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var released = false
    private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
    private let semaphore = DispatchSemaphore(value: 0)

    func blockFirstIfNeeded() {
        let (shouldBlock, waiters): (Bool, [CheckedContinuation<Void, Never>]) = lock.withLock {
            guard !claimed else { return (false, []) }
            claimed = true
            let pending = enteredContinuations
            enteredContinuations.removeAll()
            return (!released, pending)
        }
        waiters.forEach { $0.resume() }
        if shouldBlock {
            semaphore.wait()
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyClaimed: Bool = lock.withLock {
                if claimed { return true }
                enteredContinuations.append(continuation)
                return false
            }
            if alreadyClaimed {
                continuation.resume()
            }
        }
    }

    func release() {
        let shouldSignal: Bool = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }
}

/// 可切换结局的 `URLProtocol`：记录每一次真实请求，用于断言「熔断后确实没出网」。
final class BreakerProbeProtocol: URLProtocol {
    enum Mode {
        case ok
        case timeout
        case notFound
        case cancelled
    }

    nonisolated(unsafe) static var mode: Mode = .ok
    nonisolated(unsafe) static var requests: [URL] = []
    nonisolated(unsafe) static var gate: FirstRequestGate?

    /// 1×1 PNG：能真的解码出位图，才能走到「存进内存 / 字节缓存」那一步。
    private static let pngBytes = Data(base64Encoded: """
    iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==
    """)!

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let url = request.url {
            Self.requests.append(url)
        }
        let activeGate = Self.gate
        let activeMode = Self.mode
        let targetURL = request.url!
        nonisolated(unsafe) let protocolInstance = self
        let respond: @Sendable () -> Void = {
            switch activeMode {
            case .timeout:
                protocolInstance.client?.urlProtocol(protocolInstance, didFailWithError: URLError(.timedOut))
            case .cancelled:
                protocolInstance.client?.urlProtocol(protocolInstance, didFailWithError: URLError(.cancelled))
            case .notFound:
                let response = HTTPURLResponse(
                    url: targetURL,
                    statusCode: 404,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/plain"]
                )!
                protocolInstance.client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
                protocolInstance.client?.urlProtocol(protocolInstance, didLoad: Data())
                protocolInstance.client?.urlProtocolDidFinishLoading(protocolInstance)
            case .ok:
                let response = HTTPURLResponse(
                    url: targetURL,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "image/png"]
                )!
                protocolInstance.client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
                protocolInstance.client?.urlProtocol(protocolInstance, didLoad: Self.pngBytes)
                protocolInstance.client?.urlProtocolDidFinishLoading(protocolInstance)
            }
        }
        if let activeGate {
            DispatchQueue.global(qos: .userInitiated).async {
                activeGate.blockFirstIfNeeded()
                respond()
            }
        } else {
            respond()
        }
    }

    override func stopLoading() {}
}
