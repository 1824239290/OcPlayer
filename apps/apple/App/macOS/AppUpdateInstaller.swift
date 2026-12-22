import AppKit
import CryptoKit
import Darwin
import DiagnosticsKit
import Foundation
import Observation

/// macOS 应用内更新：下载 GitHub Release 的完整 zip，校验哈希和新的 app 包，
/// 原子替换当前 bundle，再安排旧进程退出后重新打开新版本。
///
/// 更新包由 app 自己的 URLSession 下载，不经过浏览器，所以不会带
/// `com.apple.quarantine`；包本身在发布时已做 ad-hoc 签名，替换前还会再验一次。
@MainActor
@Observable
final class AppUpdateInstaller {
    enum Phase: Equatable, Sendable {
        case idle
        case downloading(version: String, received: Int64, total: Int64)
        case verifying(version: String)
        case extracting(version: String)
        case ready(version: String)
        case installing(version: String)
        case failed(version: String, message: String)

        var isBusy: Bool {
            switch self {
            case .downloading, .verifying, .extracting, .installing:
                return true
            case .idle, .ready, .failed:
                return false
            }
        }
    }

    private struct StagedUpdate {
        let version: String
        let workspaceURL: URL
        /// 解压并验过签的新 app。点「重启并更新」后，它会和 bundleURL 互换位置。
        let payloadURL: URL
    }

    private(set) var phase: Phase = .idle

    @ObservationIgnored private var staged: StagedUpdate?
    @ObservationIgnored private let bundleURL: URL
    @ObservationIgnored private let terminate: @MainActor () -> Void
    @ObservationIgnored private let scheduleRelaunch: (URL, URL, pid_t) throws -> Void

    init(
        bundleURL: URL = Bundle.main.bundleURL,
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        scheduleRelaunch: @escaping (URL, URL, pid_t) throws -> Void = AppUpdateInstaller.spawnRelaunchHelper
    ) {
        self.bundleURL = bundleURL.standardizedFileURL
        self.terminate = terminate
        self.scheduleRelaunch = scheduleRelaunch
    }

    /// 发现另一个版本时，把已经准备好但不再适用的旧下载丢弃。
    func discardPreparedUpdate(ifVersionDiffersFrom version: String) {
        guard case .ready(let stagedVersion) = phase, stagedVersion != version else { return }
        discardPreparedUpdate()
    }

    /// 丢弃已准备好的更新（例如切换了更新通道）。
    func discardPreparedUpdate() {
        guard !phase.isBusy else { return }
        if let staged {
            try? FileManager.default.removeItem(at: staged.workspaceURL)
        }
        staged = nil
        phase = .idle
    }

    /// 下载、校验并解包。成功时 phase 为 `.ready(version:)`，等用户点重启。
    func downloadAndPrepare(
        release: GitHubRelease,
        sessionConfiguration: URLSessionConfiguration
    ) async {
        guard !phase.isBusy else { return }
        if case .ready = phase { return }

        let version = release.tagName
        guard let asset = release.macOSUpdateAsset else {
            phase = .failed(
                version: version,
                message: "这个版本没有提供 macOS 更新包，请前往 GitHub 下载。")
            return
        }

        cleanupStaleWorkspaces()
        phase = .downloading(version: version, received: 0, total: asset.size ?? 0)
        var workspaceURL: URL?

        do {
            let workspace = try makeWorkspace()
            workspaceURL = workspace
            let zipURL = workspace.appendingPathComponent("download.zip")
            let expected = try await Self.expectedSHA256(
                for: asset, release: release, configuration: sessionConfiguration)

            try await Self.download(
                asset: asset,
                to: zipURL,
                configuration: sessionConfiguration,
                onProgress: { [weak self] received, total in
                    Task { @MainActor [weak self] in
                        guard let self,
                              case .downloading(let current, _, _) = self.phase,
                              current == version
                        else { return }
                        self.phase = .downloading(
                            version: version,
                            received: received,
                            total: total > 0 ? total : (asset.size ?? 0))
                    }
                })

            phase = .verifying(version: version)
            let actual = try await Task.detached(priority: .userInitiated) {
                try UpdatePackage.sha256Hex(of: zipURL)
            }.value
            guard actual == expected else {
                throw UpdateInstallFailure.checksumMismatch(expected: expected, actual: actual)
            }

            phase = .extracting(version: version)
            let expectedBundleID = try UpdatePackage.bundleIdentifier(of: bundleURL)
            let payloadURL = try await Task.detached(priority: .userInitiated) {
                try UpdatePackage.extractAndVerify(
                    zipURL: zipURL,
                    workspaceURL: workspace,
                    expectedVersion: version,
                    expectedBundleIdentifier: expectedBundleID)
            }.value
            try? FileManager.default.removeItem(at: zipURL)

            staged = StagedUpdate(
                version: version, workspaceURL: workspace, payloadURL: payloadURL)
            phase = .ready(version: version)
            AppDiagnostics.logInfo("更新：已下载并准备好 \(version)")
        } catch {
            if let workspaceURL {
                try? FileManager.default.removeItem(at: workspaceURL)
            }
            staged = nil
            phase = .failed(version: version, message: Self.message(for: error))
            AppDiagnostics.logWarning(
                "更新：下载或校验失败",
                fields: [
                    "version": .string(version),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    /// 替换当前 bundle 并安排重启。失败时留在当前版本并显示错误。
    func installAndRelaunch() {
        guard case .ready(let version) = phase, let staged else { return }
        phase = .installing(version: version)

        do {
            try UpdatePackage.swapPackages(staged.payloadURL, bundleURL)
        } catch {
            try? FileManager.default.removeItem(at: staged.workspaceURL)
            self.staged = nil
            phase = .failed(version: version, message: Self.message(for: error))
            AppDiagnostics.logWarning(
                "更新：替换应用失败",
                fields: ["version": .string(version), "error": .string(error.localizedDescription)])
            return
        }

        do {
            try scheduleRelaunch(bundleURL, staged.workspaceURL, ProcessInfo.processInfo.processIdentifier)
        } catch {
            // 新包已经在 bundleURL，旧包在 payloadURL；换回来，继续运行当前版本。
            do {
                try UpdatePackage.swapPackages(staged.payloadURL, bundleURL)
                try? FileManager.default.removeItem(at: staged.workspaceURL)
                self.staged = nil
            } catch {
                AppDiagnostics.logWarning(
                    "更新：回滚替换失败",
                    fields: ["version": .string(version), "error": .string(error.localizedDescription)])
            }
            phase = .failed(version: version, message: Self.message(for: error))
            AppDiagnostics.logWarning(
                "更新：安排重启失败",
                fields: ["version": .string(version), "error": .string(error.localizedDescription)])
            return
        }

        self.staged = nil
        AppDiagnostics.logInfo("更新：已安装 \(version)，准备重启")
        terminate()
    }

    // MARK: - Workspace

    private func makeWorkspace() throws -> URL {
        let parent = bundleURL.deletingLastPathComponent()
        let workspace = parent.appendingPathComponent(
            ".ocplayer-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        } catch {
            throw UpdateInstallFailure.workspaceNotWritable(parent.path)
        }
        return workspace
    }

    /// 上次退出 / 崩溃留下的暂存目录。当前 bundle 所在目录绝不删。
    private func cleanupStaleWorkspaces() {
        let parent = bundleURL.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: nil)
        else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(".ocplayer-update-") {
            let current = bundleURL.path
            if current == entry.path || current.hasPrefix(entry.path + "/") { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // MARK: - Download

    private static func expectedSHA256(
        for asset: GitHubReleaseAsset,
        release: GitHubRelease,
        configuration: URLSessionConfiguration
    ) async throws -> String {
        if let digest = UpdatePackage.digestHex(asset.digest) {
            return digest
        }
        guard let checksumAsset = release.checksumAsset else {
            throw UpdateInstallFailure.missingChecksum
        }
        var request = URLRequest(url: checksumAsset.browserDownloadURL)
        request.timeoutInterval = 20
        request.setValue(
            "OcPlayer/\(AppVersion.currentShortVersion)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateInstallFailure.badHTTPStatus(http.statusCode)
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let checksum = UpdatePackage.checksum(named: asset.name, in: text) else {
            throw UpdateInstallFailure.missingChecksum
        }
        return checksum
    }

    private static func download(
        asset: GitHubReleaseAsset,
        to destination: URL,
        configuration: URLSessionConfiguration,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        var request = URLRequest(url: asset.browserDownloadURL)
        request.timeoutInterval = 300
        request.setValue(
            "OcPlayer/\(AppVersion.currentShortVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")

        let delegate = UpdateDownloadDelegate(destination: destination, onProgress: onProgress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let fileURL = try await delegate.start(session: session, request: request)
        if let expected = asset.size, expected > 0 {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let actual = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            guard actual == expected else {
                throw UpdateInstallFailure.sizeMismatch(expected: expected, actual: actual)
            }
        }
    }

    private static func message(for error: Error) -> String {
        if let failure = error as? UpdateInstallFailure {
            return failure.errorDescription ?? "更新失败"
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "更新下载失败：未连接网络"
            case .timedOut:
                return "更新下载失败：网络超时"
            case .cancelled:
                return "更新下载已取消"
            default:
                return "更新下载失败：\(urlError.localizedDescription)"
            }
        }
        return "更新失败：\(error.localizedDescription)"
    }

    // MARK: - Relaunch

    /// 在独立 session 里等旧进程退出，清理旧 app，再打开新 bundle。
    /// 系统 `Process` 属于旧进程的进程组，旧进程退出时会被一起收掉，所以用 posix_spawn。
    nonisolated static func spawnRelaunchHelper(
        bundleURL: URL,
        workspaceURL: URL,
        pid: pid_t
    ) throws {
        let executableName = (try? UpdatePackage.bundleInfo(at: bundleURL))?["CFBundleExecutable"] as? String
        let executableURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent(executableName ?? "OcPlayer")

        let script = """
        while kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done
        /bin/rm -rf \(shellQuote(workspaceURL.path))
        for w in 0.5 1 1 2 3 4; do
          /usr/bin/open -n \(shellQuote(bundleURL.path)) >/dev/null 2>&1 && exit 0
          /bin/sleep "$w"
        done
        [ -x \(shellQuote(executableURL.path)) ] || exit 1
        exec \(shellQuote(executableURL.path)) </dev/null >/dev/null 2>&1
        """

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw UpdateInstallFailure.relaunchFailed("无法创建重启进程")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw UpdateInstallFailure.relaunchFailed("无法创建重启进程")
        }
        defer { posix_spawnattr_destroy(&attributes) }

        posix_spawn_file_actions_addopen(
            &actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(
            &actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(
            &actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        let argvStrings: [String] = ["/bin/sh", "-c", script]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        defer {
            for pointer in argv {
                if let pointer { free(pointer) }
            }
        }

        var child: pid_t = 0
        let status = argv.withUnsafeBufferPointer { buffer in
            posix_spawn(&child, "/bin/sh", &actions, &attributes, buffer.baseAddress, environ)
        }
        guard status == 0 else {
            throw UpdateInstallFailure.relaunchFailed(
                "无法启动重启进程（errno \(status)）")
        }
    }

    nonisolated private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - URLSession download

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var finished = false

    init(destination: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func start(session: URLSession, request: URLRequest) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            session.downloadTask(with: request).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            finish(.failure(UpdateInstallFailure.badHTTPStatus(http.statusCode)))
            return
        }
        do {
            let manager = FileManager.default
            try manager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? manager.removeItem(at: destination)
            try manager.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        if let error {
            finish(.failure(error))
        } else {
            finish(.failure(UpdateInstallFailure.downloadEndedWithoutFile))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

// MARK: - File work

enum UpdatePackage {
    static func digestHex(_ digest: String?) -> String? {
        guard let digest else { return nil }
        let parts = digest.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].lowercased() == "sha256" else { return nil }
        let hex = parts[1].lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    /// 解析 `SHA256SUMS.txt` 的 `hex  filename` 行。
    static func checksum(named name: String, in sums: String) -> String? {
        for rawLine in sums.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let split = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let hash = String(line[..<split]).lowercased()
            guard hash.count == 64, hash.allSatisfy(\.isHexDigit) else { continue }
            var file = String(line[split...]).trimmingCharacters(in: .whitespaces)
            while file.hasPrefix("*") { file.removeFirst() }
            if file == name { return hash }
        }
        return nil
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        var hasher = SHA256()
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func bundleInfo(at appURL: URL) throws -> [String: Any] {
        let plistURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil)
            as? [String: Any]
        else {
            throw UpdateInstallFailure.invalidBundle("无法读取 Info.plist")
        }
        return info
    }

    static func bundleIdentifier(of appURL: URL) throws -> String {
        guard let identifier = try bundleInfo(at: appURL)["CFBundleIdentifier"] as? String,
              !identifier.isEmpty
        else {
            throw UpdateInstallFailure.invalidBundle("当前应用缺少 Bundle Identifier")
        }
        return identifier
    }

    static func extractAndVerify(
        zipURL: URL,
        workspaceURL: URL,
        expectedVersion: String,
        expectedBundleIdentifier: String
    ) throws -> URL {
        let manager = FileManager.default
        let extractURL = workspaceURL.appendingPathComponent("extract", isDirectory: true)
        try manager.createDirectory(at: extractURL, withIntermediateDirectories: true)
        do {
            try run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extractURL.path])
        } catch {
            throw UpdateInstallFailure.extractionFailed(error.localizedDescription)
        }

        let appURL = extractURL.appendingPathComponent("OcPlayer.app", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: appURL.path, isDirectory: &isDirectory), isDirectory.boolValue
        else {
            throw UpdateInstallFailure.invalidBundle("更新包里没有 OcPlayer.app")
        }

        do {
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        } catch {
            throw UpdateInstallFailure.invalidCodeSignature(error.localizedDescription)
        }

        let info = try bundleInfo(at: appURL)
        guard let identifier = info["CFBundleIdentifier"] as? String,
              identifier == expectedBundleIdentifier
        else {
            throw UpdateInstallFailure.wrongBundleIdentifier(expectedBundleIdentifier)
        }
        guard let shortVersion = info["CFBundleShortVersionString"] as? String,
              AppVersion.sanitize(shortVersion) == AppVersion.sanitize(expectedVersion)
        else {
            let actual = info["CFBundleShortVersionString"] as? String ?? "未知"
            throw UpdateInstallFailure.wrongVersion(expected: expectedVersion, actual: actual)
        }

        // 去掉 .app 后缀：暂存在应用旁边时不让 LaunchServices 把它当成第二个 OcPlayer。
        let payloadURL = workspaceURL.appendingPathComponent("payload")
        try? manager.removeItem(at: payloadURL)
        try manager.moveItem(at: appURL, to: payloadURL)
        try? manager.removeItem(at: extractURL)
        return payloadURL
    }

    /// 交换两个包的位置，成功时 postcondition 与 Magpie 的 RENAME_SWAP 一样：
    /// installed 处是新的，staged 处是旧的（旧进程还在跑它）。
    static func swapPackages(_ staged: URL, _ installed: URL) throws {
        let result = staged.withUnsafeFileSystemRepresentation { stagedPath in
            installed.withUnsafeFileSystemRepresentation { installedPath in
                renamex_np(stagedPath, installedPath, UInt32(RENAME_SWAP))
            }
        }
        if result == 0 { return }
        let savedErrno = errno
        if savedErrno != ENOTSUP && savedErrno != EINVAL && savedErrno != ENOSYS {
            throw POSIXError(POSIXErrorCode(rawValue: savedErrno) ?? .EIO)
        }

        // APFS 之外的卷不支持原子交换：退化为三次同卷 rename，结束后布局不变。
        let manager = FileManager.default
        let oldTemp = installed.deletingLastPathComponent()
            .appendingPathComponent(".ocplayer-swap-\(UUID().uuidString)")
        try manager.moveItem(at: installed, to: oldTemp)
        do {
            try manager.moveItem(at: staged, to: installed)
        } catch {
            try? manager.moveItem(at: oldTemp, to: installed)
            throw error
        }
        do {
            try manager.moveItem(at: oldTemp, to: staged)
        } catch {
            try? manager.moveItem(at: installed, to: staged)
            try? manager.moveItem(at: oldTemp, to: installed)
            throw error
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // A pipe can fill up if ditto/codesign is chatty while we waitUntilExit.
        // A temp file drains both streams without blocking the child.
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocplayer-update-tool-\(UUID().uuidString).log")
        try Data().write(to: outputURL)
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        process.standardOutput = outputHandle
        process.standardError = outputHandle
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }
        try process.run()
        process.waitUntilExit()
        try? outputHandle.close()
        guard process.terminationStatus == 0 else {
            let data = (try? Data(contentsOf: outputURL)) ?? Data()
            let output = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdateCommandFailure(
                tool: URL(fileURLWithPath: executable).lastPathComponent,
                status: process.terminationStatus,
                output: output)
        }
    }
}

private struct UpdateCommandFailure: LocalizedError {
    let tool: String
    let status: Int32
    let output: String

    var errorDescription: String? {
        output.isEmpty
            ? "\(tool) 退出码 \(status)"
            : "\(tool) 退出码 \(status)：\(output.prefix(500))"
    }
}

private enum UpdateInstallFailure: LocalizedError {
    case missingChecksum
    case checksumMismatch(expected: String, actual: String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case badHTTPStatus(Int)
    case downloadEndedWithoutFile
    case workspaceNotWritable(String)
    case extractionFailed(String)
    case invalidBundle(String)
    case wrongBundleIdentifier(String)
    case wrongVersion(expected: String, actual: String)
    case invalidCodeSignature(String)
    case relaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingChecksum:
            return "这个版本没有提供可校验的更新摘要，请前往 GitHub 手动下载。"
        case .checksumMismatch:
            return "下载的更新包校验失败，请重试。"
        case .sizeMismatch(let expected, let actual):
            return "下载的更新包大小不对（应为 \(expected) 字节，实际 \(actual) 字节）。"
        case .badHTTPStatus(let code):
            return "下载更新失败（HTTP \(code)）"
        case .downloadEndedWithoutFile:
            return "下载更新失败：没有收到文件"
        case .workspaceNotWritable(let path):
            return "无法在 \(path) 写入更新文件。请把 OcPlayer 移到「应用程序」文件夹后再试，或前往 GitHub 手动下载。"
        case .extractionFailed(let detail):
            return "解压更新包失败：\(detail)"
        case .invalidBundle(let detail):
            return "更新包无效：\(detail)"
        case .wrongBundleIdentifier:
            return "更新包不是 OcPlayer，已取消安装。"
        case .wrongVersion(let expected, let actual):
            return "更新包版本不匹配（期望 \(expected)，实际 \(actual)），已取消安装。"
        case .invalidCodeSignature(let detail):
            return "更新包的代码签名无效，已取消安装：\(detail)"
        case .relaunchFailed(let detail):
            return "无法安排重启：\(detail)"
        }
    }
}
