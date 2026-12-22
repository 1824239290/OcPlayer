import Foundation
import XCTest
@testable import OcPlayer

#if os(macOS)
@MainActor
final class AppUpdateInstallerTests: XCTestCase {
    private var temporaryRoots: [URL] = []

    override func tearDown() async throws {
        for root in temporaryRoots {
            try? FileManager.default.removeItem(at: root)
        }
        temporaryRoots = []
        MockURLProtocol.handler = nil
        try await super.tearDown()
    }

    // MARK: - Model / checksum parsing

    func testMacOSUpdateAssetSelectionSkipsOtherFiles() throws {
        let release = GitHubRelease(
            tagName: "v1.2.0",
            htmlURL: URL(string: "https://example.invalid/release")!,
            assets: [
                asset("OcPlayer-v1.2.0-macOS-arm64.dmg"),
                asset("OcPlayer-v1.2.0-macOS-arm64.dSYM.zip"),
                asset("OcPlayer-v1.2.0-ios-unsigned.ipa"),
                asset("OcPlayer-v1.2.0-macOS-arm64.zip"),
                asset("SHA256SUMS.txt"),
            ])

        XCTAssertEqual(release.macOSUpdateAsset?.name, "OcPlayer-v1.2.0-macOS-arm64.zip")
        XCTAssertEqual(release.checksumAsset?.name, "SHA256SUMS.txt")
        XCTAssertNil(
            GitHubRelease(
                tagName: "v1.2.0",
                htmlURL: release.htmlURL,
                assets: [asset("OcPlayer-v1.2.0-macOS-arm64.dmg")]
            ).macOSUpdateAsset)
    }

    func testDigestAndSumsParsing() {
        let hash = String(repeating: "ab", count: 32)
        XCTAssertEqual(UpdatePackage.digestHex("sha256:\(hash.uppercased())"), hash)
        XCTAssertNil(UpdatePackage.digestHex("sha512:\(hash)"))
        XCTAssertNil(UpdatePackage.digestHex("sha256:not-hex"))
        XCTAssertNil(UpdatePackage.digestHex(nil))

        let sums = """
        \(hash)  OcPlayer-v1.2.0-macOS-arm64.zip
        \(String(repeating: "cd", count: 32))  OcPlayer-v1.2.0-macOS-arm64.dmg
        """
        XCTAssertEqual(
            UpdatePackage.checksum(named: "OcPlayer-v1.2.0-macOS-arm64.zip", in: sums),
            hash)
        XCTAssertNil(UpdatePackage.checksum(named: "missing.zip", in: sums))
    }

    // MARK: - Download → verify → install

    func testInAppDownloadPreparesAndInstallsSignedApp() async throws {
        let root = try makeTemporaryRoot()
        let installed = root.appendingPathComponent("Applications/OcPlayer.app", isDirectory: true)
        try makeDummyApp(at: installed, version: "0.4.1", bundleID: "dev.jumusu.OcPlayer.test")

        let newApp = root.appendingPathComponent("new/OcPlayer.app", isDirectory: true)
        try makeDummyApp(at: newApp, version: "99.0.0", bundleID: "dev.jumusu.OcPlayer.test")
        let zipURL = root.appendingPathComponent("new.zip")
        try runProcess(
            "/usr/bin/ditto",
            ["-c", "-k", "--keepParent", newApp.path, zipURL.path])
        let zipData = try Data(contentsOf: zipURL)
        let digest = try UpdatePackage.sha256Hex(of: zipURL)

        let release = makeRelease(
            tag: "v99.0.0",
            assetName: "OcPlayer-v99.0.0-macOS-arm64.zip",
            size: Int64(zipData.count),
            digest: "sha256:\(digest)")

        let checker = makeChecker(root: root, installed: installed)
        try installMockResponses(release: release, zipData: zipData)

        await checker.checkForUpdates(isUserInitiated: true)
        guard case .updateAvailable(let found) = checker.state else {
            return XCTFail("expected updateAvailable, got \(checker.state)")
        }
        XCTAssertEqual(found.tagName, "v99.0.0")
        XCTAssertNotNil(found.macOSUpdateAsset)

        await checker.downloadUpdate(found)
        XCTAssertEqual(checker.installer.phase, .ready(version: "v99.0.0"))
        XCTAssertEqual(try appVersion(at: installed), "0.4.1", "下载准备阶段不能动正在运行的包")

        checker.installAndRestartForUpdate()

        XCTAssertEqual(try appVersion(at: installed), "99.0.0")
        let staged = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("Applications"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".ocplayer-update-") }
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(
            try appVersion(at: staged[0].appendingPathComponent("payload")), "0.4.1",
            "旧包要在原位置留到旧进程退出")
    }

    func testWrongChecksumFailsAndLeavesInstalledAppAlone() async throws {
        let root = try makeTemporaryRoot()
        let installed = root.appendingPathComponent("Applications/OcPlayer.app", isDirectory: true)
        try makeDummyApp(at: installed, version: "0.4.1", bundleID: "dev.jumusu.OcPlayer.test")

        let newApp = root.appendingPathComponent("new/OcPlayer.app", isDirectory: true)
        try makeDummyApp(at: newApp, version: "99.0.0", bundleID: "dev.jumusu.OcPlayer.test")
        let zipURL = root.appendingPathComponent("new.zip")
        try runProcess(
            "/usr/bin/ditto",
            ["-c", "-k", "--keepParent", newApp.path, zipURL.path])
        let zipData = try Data(contentsOf: zipURL)
        let release = makeRelease(
            tag: "v99.0.0",
            assetName: "OcPlayer-v99.0.0-macOS-arm64.zip",
            size: Int64(zipData.count),
            digest: "sha256:\(String(repeating: "0", count: 64))")

        let checker = makeChecker(root: root, installed: installed)
        try installMockResponses(release: release, zipData: zipData)
        await checker.checkForUpdates(isUserInitiated: true)
        guard case .updateAvailable(let found) = checker.state else {
            return XCTFail("expected updateAvailable")
        }

        await checker.downloadUpdate(found)

        guard case .failed(let version, let message) = checker.installer.phase else {
            return XCTFail("expected failed, got \(checker.installer.phase)")
        }
        XCTAssertEqual(version, "v99.0.0")
        XCTAssertEqual(message, "下载的更新包校验失败，请重试。")
        XCTAssertEqual(try appVersion(at: installed), "0.4.1")
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("Applications"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".ocplayer-update-") }
        XCTAssertTrue(leftovers.isEmpty, "校验失败要清掉暂存目录")
    }

    func testRelaunchHelperWaitsForOldProcessAndClearsWorkspace() async throws {
        let root = try makeTemporaryRoot()
        let bundle = root.appendingPathComponent("OcPlayer.app", isDirectory: true)
        try makeDummyApp(at: bundle, version: "0.4.1", bundleID: "dev.jumusu.OcPlayer.test")
        let workspace = root.appendingPathComponent(".ocplayer-update-test", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.8"]
        try sleeper.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
        }

        try AppUpdateInstaller.spawnRelaunchHelper(
            bundleURL: bundle, workspaceURL: workspace, pid: sleeper.processIdentifier)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.path))

        let deadline = Date().addingTimeInterval(6)
        while FileManager.default.fileExists(atPath: workspace.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: workspace.path),
            "旧进程退出后，独立 session 的 helper 应清掉暂存目录")
    }

    // MARK: - Helpers

    private func asset(_ name: String) -> GitHubReleaseAsset {
        GitHubReleaseAsset(
            name: name,
            browserDownloadURL: URL(string: "https://example.invalid/\(name)")!,
            size: 1)
    }

    private func makeRelease(
        tag: String,
        assetName: String,
        size: Int64,
        digest: String
    ) -> GitHubRelease {
        GitHubRelease(
            tagName: tag,
            name: "OcPlayer \(tag)",
            body: "test release",
            htmlURL: URL(string: "https://example.invalid/releases/\(tag)")!,
            assets: [
                GitHubReleaseAsset(
                    name: assetName,
                    browserDownloadURL: URL(string: "https://example.invalid/\(assetName)")!,
                    size: size,
                    digest: digest)
            ])
    }

    private func makeChecker(root: URL, installed: URL) -> AppUpdateChecker {
        let checker = AppUpdateChecker(
            repoOwner: "test",
            repoName: "test",
            session: URLSession(configuration: TestSupport.mockedSessionConfiguration()),
            defaults: TestSupport.isolatedDefaults("AppUpdateInstallerTests.\(UUID().uuidString)"),
            checkInterval: 0,
            currentReleaseTag: "v0.4.1")
        checker.installer = AppUpdateInstaller(
            bundleURL: installed,
            terminate: {},
            scheduleRelaunch: { _, _, _ in })
        return checker
    }

    private func installMockResponses(release: GitHubRelease, zipData: Data) throws {
        let encoder = JSONEncoder()
        let releaseData = try encoder.encode(release)
        MockURLProtocol.handler = { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.path.hasSuffix("/releases") {
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"])!
                return (response, releaseData)
            }
            if url.absoluteString == release.macOSUpdateAsset?.browserDownloadURL.absoluteString {
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/zip",
                        "Content-Length": "\(zipData.count)",
                    ])!
                return (response, zipData)
            }
            throw URLError(.badURL)
        }
    }

    private func makeTemporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OcPlayerUpdateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        temporaryRoots.append(root)
        return root
    }

    private func makeDummyApp(at appURL: URL, version: String, bundleID: String) throws {
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleExecutable": "OcPlayer",
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "1",
            "CFBundlePackageType": "APPL",
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "/usr/bin/true"),
            to: macOS.appendingPathComponent("OcPlayer"))
        try runProcess("/usr/bin/codesign", ["--force", "--sign", "-", appURL.path])
    }

    private func appVersion(at appURL: URL) throws -> String {
        try UpdatePackage.bundleInfo(at: appURL)["CFBundleShortVersionString"] as? String ?? ""
    }

    @discardableResult
    private func runProcess(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if process.terminationStatus != 0 {
            XCTFail(
                "\(executable) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): "
                    + String(decoding: data, as: UTF8.self))
            throw URLError(.cannotDecodeContentData)
        }
        return data
    }
}
#endif
