import DiagnosticsKit
import Foundation
import Observation

/// App 版本信息工具
public enum AppVersion {
    public static var currentShortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    public static var currentBuildVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    /// 当前安装包对应的完整发布 tag。发布脚本注入 `ReleaseTag`，开发包和旧版包
    /// 没有该字段时按稳定版本回退。
    public static var currentReleaseTag: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "ReleaseTag") as? String {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tag.isEmpty, !tag.contains("$("), tag.first == "v" || tag.first == "V" {
                return tag
            }
        }
        return "v\(currentShortVersion)"
    }

    /// 构建时注入的 Git commit 标识（如 "e657463"、"e657463-dirty" 或本地 Xcode 调试 "dev"）
    public static var gitCommit: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "GitCommit") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "$(GIT_COMMIT_HASH)" else {
            return nil
        }
        return trimmed
    }

    public static var displayString: String {
        let release = currentReleaseTag
        if let commit = gitCommit {
            return "\(release) (Build \(currentBuildVersion) · \(commit))"
        }
        return "\(release) (Build \(currentBuildVersion))"
    }

    /// 比较两个版本号（如 "1.2.0" 和 "1.2.1" 或带 "v" 前缀）
    /// - Returns: `.orderedAscending` 表示 remote > current（有新版）
    public static func compare(current: String, remote: String) -> ComparisonResult {
        let cleanCurrent = sanitize(current)
        let cleanRemote = sanitize(remote)

        let v1Components = cleanCurrent.split(separator: ".").compactMap { Int($0) }
        let v2Components = cleanRemote.split(separator: ".").compactMap { Int($0) }

        let maxCount = max(v1Components.count, v2Components.count)
        if maxCount == 0 { return .orderedSame }

        for i in 0..<maxCount {
            let part1 = i < v1Components.count ? v1Components[i] : 0
            let part2 = i < v2Components.count ? v2Components[i] : 0
            if part1 < part2 {
                return .orderedAscending // remote is newer
            } else if part1 > part2 {
                return .orderedDescending // current is newer
            }
        }
        let currentParts = prereleaseIdentifiers(current)
        let remoteParts = prereleaseIdentifiers(remote)
        if currentParts == nil && remoteParts != nil { return .orderedDescending }
        if currentParts != nil && remoteParts == nil { return .orderedAscending }
        guard let currentParts, let remoteParts else { return .orderedSame }
        for i in 0..<max(currentParts.count, remoteParts.count) {
            guard i < currentParts.count else { return .orderedAscending }
            guard i < remoteParts.count else { return .orderedDescending }
            let left = currentParts[i]
            let right = remoteParts[i]
            if let leftNumber = Int(left), let rightNumber = Int(right) {
                if leftNumber < rightNumber { return .orderedAscending }
                if leftNumber > rightNumber { return .orderedDescending }
            } else if let _ = Int(left) {
                return .orderedAscending
            } else if let _ = Int(right) {
                return .orderedDescending
            } else {
                let result = left.compare(right, options: .literal)
                if result != .orderedSame { return result }
            }
        }
        return .orderedSame
    }

    /// 按点拆分预发布标识。加号后的构建元数据不参与版本先后比较。
    private static func prereleaseIdentifiers(_ version: String) -> [String]? {
        var v = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.hasPrefix("v") || v.hasPrefix("V") { v.removeFirst() }
        v = v.split(separator: "+", maxSplits: 1).first.map(String.init) ?? v
        guard let separator = v.firstIndex(of: "-") else { return nil }
        let suffix = String(v[v.index(after: separator)...])
        return suffix.isEmpty ? nil : suffix.split(separator: ".").map(String.init)
    }

    public static func isNewer(remote: String, than current: String = currentReleaseTag) -> Bool {
        compare(current: current, remote: remote) == .orderedAscending
    }

    public static func sanitize(_ version: String) -> String {
        var v = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.hasPrefix("v") || v.hasPrefix("V") {
            v.removeFirst()
        }
        // 截取到第一个非数字且非点号的字符（例如 1.0.0-beta -> 1.0.0）
        if let nonNumericIndex = v.firstIndex(where: { !$0.isNumber && $0 != "." }) {
            v = String(v[..<nonNumericIndex])
        }
        return v
    }
}

public enum UpdateChannel: String, Codable, Sendable, CaseIterable {
    case stable
    case preview

    public var title: String {
        switch self {
        case .stable: return "正式版"
        case .preview: return "Preview"
        }
    }
}

public struct GitHubReleaseAsset: Codable, Sendable, Identifiable {
    public var id: String { browserDownloadURL.absoluteString }
    public let name: String
    public let browserDownloadURL: URL
    public let size: Int64?
    /// GitHub 现在直接给资产算好的摘要，例如 `sha256:...`；旧发布可能没有。
    public let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
        case digest
    }

    public init(
        name: String,
        browserDownloadURL: URL,
        size: Int64? = nil,
        digest: String? = nil
    ) {
        self.name = name
        self.browserDownloadURL = browserDownloadURL
        self.size = size
        self.digest = digest
    }
}

/// GitHub Release 数据模型
public struct GitHubRelease: Codable, Sendable, Identifiable {
    public var id: String { tagName }
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlURL: URL
    public let publishedAt: Date?
    public let isPrerelease: Bool?
    public let isDraft: Bool?
    public let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case isPrerelease = "prerelease"
        case isDraft = "draft"
        case assets
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try values.decode(String.self, forKey: .tagName)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        body = try values.decodeIfPresent(String.self, forKey: .body)
        htmlURL = try values.decode(URL.self, forKey: .htmlURL)
        publishedAt = try values.decodeIfPresent(Date.self, forKey: .publishedAt)
        isPrerelease = try values.decodeIfPresent(Bool.self, forKey: .isPrerelease)
        isDraft = try values.decodeIfPresent(Bool.self, forKey: .isDraft)
        assets = try values.decodeIfPresent([GitHubReleaseAsset].self, forKey: .assets) ?? []
    }

    public init(
        tagName: String,
        name: String? = nil,
        body: String? = nil,
        htmlURL: URL,
        publishedAt: Date? = nil,
        isPrerelease: Bool? = nil,
        isDraft: Bool? = nil,
        assets: [GitHubReleaseAsset] = []
    ) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease
        self.isDraft = isDraft
        self.assets = assets
    }

    public var isStable: Bool {
        isPrerelease != true && tagName.split(separator: "+", maxSplits: 1).first?.contains("-") != true
    }

    /// 发布资产上传完成后才提示对应平台升级。
    public var hasCompatibleAppleAsset: Bool {
        #if os(iOS) || os(tvOS)
        return assets.contains { $0.name.lowercased().contains("ios") && $0.name.lowercased().hasSuffix(".ipa") }
        #else
        return assets.contains { asset in
            let name = asset.name.lowercased()
            return name.contains("macos") && !name.contains(".dsym.") && (name.hasSuffix(".dmg") || name.hasSuffix(".zip"))
        }
        #endif
    }
}

extension GitHubRelease {
    /// macOS 应用内更新要下载的完整 zip（不是 dmg，也不是 dSYM / iOS 资产）。
    public var macOSUpdateAsset: GitHubReleaseAsset? {
        let expected = "OcPlayer-\(tagName)-macOS-arm64.zip"
        if let exact = assets.first(where: { $0.name == expected }) {
            return exact
        }
        return assets.first {
            $0.name.contains("-macOS-arm64")
                && $0.name.hasSuffix(".zip")
                && !$0.name.contains(".dSYM")
        }
    }

    /// 兼容没有 `digest` 字段的旧 Release：从同页的 SHA256SUMS.txt 取哈希。
    public var checksumAsset: GitHubReleaseAsset? {
        assets.first { $0.name == "SHA256SUMS.txt" }
    }
}

/// GitHub Release 检查服务
@Observable
@MainActor
public final class AppUpdateChecker {
    public enum State: Equatable, Sendable {
        case idle
        case checking
        case upToDate(version: String)
        case updateAvailable(GitHubRelease)
        case failed(String)

        public static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.checking, .checking):
                return true
            case (.upToDate(let v1), .upToDate(let v2)):
                return v1 == v2
            case (.updateAvailable(let r1), .updateAvailable(let r2)):
                return r1.tagName == r2.tagName
            case (.failed(let m1), .failed(let m2)):
                return m1 == m2
            default:
                return false
            }
        }
    }

    /// 默认域走 `OcPlayerStorage.defaultPreferences`：自动化运行（`OCPLAYER_ISOLATED_STORAGE=1`）
    /// 落到隔离域 —— 「上次检查时间」这类写入不该落在开发者本机的真实偏好里。
    public static let shared = AppUpdateChecker(defaults: OcPlayerStorage.defaultPreferences)

    public private(set) var channel: UpdateChannel
    private var checkGeneration = 0
    #if os(macOS)
    /// 下载/解包期间的检查（例如用户切换更新通道）不能直接丢弃，等收尾后补跑。
    private var checkAfterPreparedUpdate = false
    #endif

    public private(set) var state: State = .idle

    #if os(macOS)
    /// macOS 应用内下载、校验、替换、重启。检查结果仍在 `state`；下载进度在这里。
    var installer = AppUpdateInstaller()
    #endif

    /// 上一次**拿到结果**（含 404 兜底）的时间。持久化：冷启动的自动检查按它节流。
    public var lastCheckedDate: Date? {
        guard let stamp = defaults.object(forKey: SettingsKeys.updateLastCheckedAt) as? Double else {
            return nil
        }
        return Date(timeIntervalSince1970: stamp)
    }

    /// 触发弹窗展示的 Release 对象（置空则关闭弹窗）
    public var promptRelease: GitHubRelease?

    /// 用户选择忽略提醒的版本号
    public var ignoredVersion: String? {
        get { defaults.string(forKey: SettingsKeys.updateIgnoredVersion) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: SettingsKeys.updateIgnoredVersion)
            } else {
                defaults.removeObject(forKey: SettingsKeys.updateIgnoredVersion)
            }
        }
    }

    public let repoOwner: String
    public let repoName: String
    private let session: URLSession
    private let defaults: UserDefaults
    /// 自动检查（启动 / 进设置页）的最短间隔；用户点「检查」不走节流。
    private let checkInterval: TimeInterval
    private let currentReleaseTag: String

    public init(
        repoOwner: String? = nil,
        repoName: String? = nil,
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        checkInterval: TimeInterval = 24 * 60 * 60,
        currentReleaseTag: String = AppVersion.currentReleaseTag
    ) {
        // 仓库归属从 Info.plist 读（挪窝只改 plist，不动代码）；缺省兜底旧值，
        // 测试可显式注入。
        let configured = Self.configuredRepo()
        self.repoOwner = repoOwner ?? configured.owner
        self.repoName = repoName ?? configured.name
        self.session = session
        self.defaults = defaults
        self.checkInterval = checkInterval
        self.currentReleaseTag = currentReleaseTag
        self.channel = UpdateChannel(rawValue: defaults.string(forKey: SettingsKeys.updateChannel) ?? "") ?? .stable
    }

    private static func configuredRepo() -> (owner: String, name: String) {
        let info = Bundle.main.infoDictionary
        guard let owner = info?["GitHubRepoOwner"] as? String,
              let name = info?["GitHubRepoName"] as? String
        else { return ("1824239290", "OcPlayer") }
        return (owner, name)
    }

    /// 忽略指定版本的自动弹窗提醒
    public func ignoreVersion(_ version: String) {
        ignoredVersion = version
        if promptRelease?.tagName == version {
            promptRelease = nil
        }
    }

    /// 清除已忽略的版本记录
    public func clearIgnoredVersion() {
        ignoredVersion = nil
    }

    /// 切换通道后立即允许下一次检查。忽略记录按完整 tag 保留。
    public func setChannel(_ value: UpdateChannel) {
        guard channel != value else { return }
        channel = value
        checkGeneration += 1
        #if os(macOS)
        if installer.phase.isBusy {
            checkAfterPreparedUpdate = true
        } else {
            installer.discardPreparedUpdate()
        }
        #endif
        defaults.set(value.rawValue, forKey: SettingsKeys.updateChannel)
        defaults.removeObject(forKey: SettingsKeys.updateLastCheckedAt)
        state = .idle
        promptRelease = nil
    }

    /// 检查更新
    /// - Parameter isUserInitiated: 是否为用户主动点击（若是且有新版，无论是否曾被忽略均弹出弹窗）
    public func checkForUpdates(isUserInitiated: Bool = false) async {
        #if os(macOS)
        // 下载 / 解包 / 安装不能和一次新检查同时改 state。
        if installer.phase.isBusy {
            checkAfterPreparedUpdate = true
            return
        }
        #endif
        // 冷启动每次都直打 GitHub API 既没必要也容易撞限流：自动检查按间隔节流。
        // 用户点按钮永远放行——他明确要看结果，缓存 24h 反而是坏体验。
        if !isUserInitiated, let last = lastCheckedDate,
           Date().timeIntervalSince(last) < checkInterval {
            return
        }
        checkGeneration += 1
        let generation = checkGeneration
        let selectedChannel = channel
        state = .checking
        do {
            guard let url = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases?per_page=100") else {
                state = .failed("无效的请求地址")
                return
            }

            var nextURL: URL? = url
            var visited = Set<URL>()
            var release: GitHubRelease?
            while let pageURL = nextURL, visited.count < 20 {
                guard visited.insert(pageURL).inserted else {
                    state = .failed("更新服务返回了重复的分页地址")
                    return
                }
                var request = URLRequest(url: pageURL)
                request.httpMethod = "GET"
                request.timeoutInterval = 12
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("OcPlayer/\(AppVersion.currentShortVersion)", forHTTPHeaderField: "User-Agent")

                let (data, response) = try await session.data(for: request)
                guard generation == checkGeneration else { return }
                guard let httpResponse = response as? HTTPURLResponse else {
                    state = .failed("服务器响应无效")
                    return
                }
                if httpResponse.statusCode == 404 {
                    AppDiagnostics.logWarning(
                        "更新检查 404：仓库无 Release 或仓库地址已变更",
                        fields: ["owner": .string(repoOwner), "repo": .string(repoName)])
                    break
                }
                guard (200...299).contains(httpResponse.statusCode) else {
                    state = .failed(httpResponse.statusCode == 403
                        ? "GitHub 访问频繁，请稍后重试"
                        : "请求失败 (\(httpResponse.statusCode))")
                    return
                }

                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let releases: [GitHubRelease]
                if let list = try? decoder.decode([GitHubRelease].self, from: data) {
                    releases = list
                } else {
                    releases = [try decoder.decode(GitHubRelease.self, from: data)]
                }
                for candidate in releases {
                    guard candidate.isDraft != true,
                          candidate.isStable || selectedChannel == .preview,
                          candidate.tagName.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?$"#, options: .regularExpression) != nil,
                          candidate.hasCompatibleAppleAsset else { continue }
                    if release == nil || AppVersion.isNewer(remote: candidate.tagName, than: release!.tagName) {
                        release = candidate
                    }
                }

                nextURL = nil
                if let link = httpResponse.value(forHTTPHeaderField: "Link"),
                   let match = link.range(of: #"<[^>]+>;\s*rel="next""#, options: .regularExpression),
                   let closing = link[match].firstIndex(of: ">") {
                    let address = String(link[link.index(after: match.lowerBound)..<closing])
                    guard let next = URL(string: address, relativeTo: pageURL)?.absoluteURL,
                          next.scheme == url.scheme, next.host == url.host, next.port == url.port else {
                        state = .failed("更新服务返回了无效的分页地址")
                        return
                    }
                    nextURL = next
                }
            }

            stampLastChecked()

            if let release, AppVersion.isNewer(remote: release.tagName, than: currentReleaseTag) {
                #if os(macOS)
                installer.discardPreparedUpdate(ifVersionDiffersFrom: release.tagName)
                #endif
                state = .updateAvailable(release)

                if isUserInitiated {
                    promptRelease = release
                } else if ignoredVersion != release.tagName {
                    // 启动自动检查时，未被忽略的新版本自动弹出弹窗
                    promptRelease = release
                }
            } else {
                state = .upToDate(version: release?.tagName ?? currentReleaseTag)
            }
        } catch {
            guard generation == checkGeneration else { return }
            // 请求被取消（设置页离页 `.task` 收尾）不是错误：复位 idle 让下次进来能自愈。
            // 原先落 default 分支写 `网络异常: cancelled`，而重进设置页有 `.idle` 守卫——
            // 错误态就此钉死，只能靠手动点「重试」。
            if Self.isCancellation(error) {
                state = .idle
                return
            }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .notConnectedToInternet:
                    state = .failed("未连接网络")
                case .timedOut:
                    state = .failed("网络超时")
                case .cannotFindHost, .cannotConnectToHost:
                    state = .failed("无法连接 GitHub")
                default:
                    state = .failed("网络异常: \(urlError.localizedDescription)")
                }
            } else {
                state = .failed("检查失败: \(error.localizedDescription)")
            }
        }
    }

    #if os(macOS)
    /// 在 App 内下载并准备好这个版本的更新包。完成后 `installer.phase` 为 `.ready`，
    /// 由用户点「重启并更新」再替换正在运行的 bundle。
    public func downloadUpdate(_ release: GitHubRelease) async {
        guard case .updateAvailable(let current) = state,
              current.tagName == release.tagName
        else { return }
        guard !installer.phase.isBusy else { return }
        await installer.downloadAndPrepare(
            release: release,
            sessionConfiguration: session.configuration)
        if checkAfterPreparedUpdate {
            checkAfterPreparedUpdate = false
            installer.discardPreparedUpdate()
            await checkForUpdates(isUserInitiated: true)
        }
    }

    /// 替换 bundle、安排退场后重启，并请求 App 退出。失败时 installer.phase 变为 `.failed`。
    public func installAndRestartForUpdate() {
        guard case .updateAvailable = state else { return }
        installer.installAndRelaunch()
    }
    #endif

    /// 只有「拿到结果」才落时间戳：失败不记，下次冷启动照常重试（本来也只试一次）。
    private func stampLastChecked() {
        defaults.set(Date().timeIntervalSince1970, forKey: SettingsKeys.updateLastCheckedAt)
    }

    /// 取消判据。委托给唯一真源 —— 这里早先是**第三份副本**，而且比真源更宽：
    /// 只查 `code == NSURLErrorCancelled`、**不查 domain**，于是
    /// `NSError(domain: "SomeOtherDomain", code: -999)` 会被误判成取消
    /// （`CancellationClassifierTests` 明确断言它**不算**取消）。
    /// `Task.isCancelled` 保留在前：本类型比分类器多知道一层「当前任务已取消」。
    private static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || CancellationClassifier.isCancellation(error)
    }
}
