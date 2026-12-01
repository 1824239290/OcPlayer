import DanmakuKit
import Foundation
import PlaybackKit
import OcPlayerCore
#if canImport(UIKit)
import UIKit
#endif

/// 配置备份摘要，用于导入前的二次确认弹窗。
///
/// 存在的意义：导入是**覆盖**操作，用户必须先看清「这个文件里有什么」再决定。
/// 凭据只回显尾 4 位（与 `TMDbCoordinator.apiKeyDisplay` 同一取舍：避免肩窥与截图泄露）。
struct BackupSummary: Sendable, Equatable {
    var hasTMDb: Bool
    /// TMDB Key 尾 4 位（形如 `••••abcd`），未配置时为 nil。
    var tmdbKeyTail: String?
    var tmdbLanguage: String?
    var hasPlayback: Bool
    var hasDanmaku: Bool
    var hasGeneral: Bool
    /// 备份里带镜像源配置（设置 → 镜像源的四个键）。
    var hasMirror: Bool
    var bangumiMirrorRootDomain: String? = nil
    var tmdbMirrorAPIBaseURL: String? = nil
    var tmdbMirrorImageBaseURL: String? = nil
    var dandanplayGatewayURL: String? = nil
    var exportedAtFormatted: String
    var deviceName: String?
}

/// 配置备份的导出 / 解析 / 恢复。
///
/// ## 为什么不用 iCloud API
///
/// 原生 `NSUbiquitousKeyValueStore` / CloudKit 需要付费开发者账号 + iCloud
/// Entitlements + 正式签名，而本项目发行包是 ad-hoc / 侧载（见 README「下载」）。
/// 换一条路：导出成普通文件，交给系统文件选择器 —— 用户自己就能存进
/// **iCloud 云盘**或走**隔空投送**，零门槛、零账号要求，且数据始终在用户手里。
///
/// ## 与 UserDefaults 的关系
///
/// 所有偏好最终都写回 `UserDefaults`（key 见 `SettingsKeys` 与各域包的 store）。
/// 本类型**不持有** `AppModel`，也不依赖 `DanmakuModel`：导出只要一个网关字符串，
/// 写回只要一个 `DandanplaySettingsStore`（它自己就能注入 `UserDefaults`）。
/// 于是整条链路都能用独立 suite 测——`.standard` 在测试宿主里是**真实的用户域**，
/// 写进去会污染本机设置；而构造 `DanmakuModel` 还会真的建出 Application Support 目录。
@MainActor
enum ConfigBackupCoordinator {

    /// 当前格式版本。加字段不需要动它；**语义变了才 +1**（读的时候 `> 1` 拒绝）。
    nonisolated static let formatVersion = 1
    /// 配置通常只有几 KiB；允许通用数据类型后，误选媒体文件也不能整文件载入内存。
    nonisolated static let maximumImportBytes = 8 * 1024 * 1024

    nonisolated private static let sharedBackup = OcpSettingsBackup()
    nonisolated static var isCoreBackupActive: Bool { sharedBackup != nil }

    nonisolated private static func mapped<T>(_ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch let error as OcpSettingsBackup.Failure {
            switch error.kind {
            case "emptyData": throw ConfigBackupError.emptyData
            case "unsupportedVersion": throw ConfigBackupError.unsupportedVersion(error.version ?? 0)
            default: throw ConfigBackupError.invalidFormat(error.message)
            }
        }
    }
    static func makeBackup(tmdb: TMDbCoordinator, dandanplayGatewayURL: String? = nil,
                           defaults: UserDefaults = .standard, deviceName: String? = nil,
                           appVersion: String? = nil) throws -> AppConfigBackup {
        guard let sharedBackup else {
            return nativeMakeBackup(tmdb: tmdb, dandanplayGatewayURL: dandanplayGatewayURL,
                                    defaults: defaults, deviceName: deviceName, appVersion: appVersion)
        }
        let formatter = ISO8601DateFormatter()
        let projection = try mapped {
            try sharedBackup.snapshot(preferences: preferenceFacts(in: defaults), tmdb: [
                "apiKey": tmdb.rawAPIKey as Any, "language": tmdb.language,
                "preferText": tmdb.preferText, "replaceImages": tmdb.replaceImages,
                "showPlaceholders": tmdb.showPlaceholders, "cacheDays": tmdb.cacheDays,
            ], exportedAt: formatter.string(from: Date()), appVersion: appVersion ?? AppVersion.currentShortVersion,
               deviceName: deviceName ?? currentDeviceName(), dandanplayGatewayURL: dandanplayGatewayURL)
        }
        return try nativeDecode(projection.backupData)
    }
    nonisolated private static func decodeModel(_ data: Data) throws -> AppConfigBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AppConfigBackup.self, from: data)
    }
    nonisolated static func encode(_ backup: AppConfigBackup) throws -> Data {
        let native = try nativeEncode(backup)
        guard let sharedBackup else { return native }
        let projection = try mapped { try sharedBackup.prepare(native) }
        return try nativeEncode(decodeModel(projection.backupData))
    }
    nonisolated static func decode(_ data: Data) throws -> AppConfigBackup {
        guard let sharedBackup else { return try nativeDecode(data) }
        let projection = try mapped { try sharedBackup.decode(data) }
        return try nativeDecode(projection.backupData)
    }
    nonisolated static func summary(of backup: AppConfigBackup) throws -> BackupSummary {
        guard let sharedBackup else { return nativeSummary(of: backup) }
        let projection = try mapped { try sharedBackup.prepare(nativeEncode(backup)) }
        let core = projection.summary
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium; formatter.timeStyle = .short
        return BackupSummary(hasTMDb: core.hasTMDb, tmdbKeyTail: core.tmdbKeyTail,
            tmdbLanguage: core.tmdbLanguage, hasPlayback: core.hasPlayback,
            hasDanmaku: core.hasDanmaku, hasGeneral: core.hasGeneral, hasMirror: core.hasMirror,
            bangumiMirrorRootDomain: backup.mirror?.bangumiEnabled == true ? normalizedNonEmpty(backup.mirror?.bangumiRootDomain) : nil,
            tmdbMirrorAPIBaseURL: backup.mirror?.tmdbEnabled == true ? normalizedNonEmpty(backup.mirror?.tmdbAPIBaseURL) : nil,
            tmdbMirrorImageBaseURL: backup.mirror?.tmdbEnabled == true ? normalizedNonEmpty(backup.mirror?.tmdbImageBaseURL) : nil,
            dandanplayGatewayURL: normalizedNonEmpty(backup.danmaku?.dandanplayGatewayURL),
            exportedAtFormatted: formatter.string(from: backup.exportedAt), deviceName: core.deviceName)
    }
    static func applyBackup(_ backup: AppConfigBackup, tmdb: TMDbCoordinator,
                            dandanplayStore: DandanplaySettingsStore? = nil,
                            defaults: UserDefaults = .standard) throws {
        guard let sharedBackup else {
            nativeApplyBackup(backup, tmdb: tmdb, dandanplayStore: dandanplayStore, defaults: defaults)
            return
        }
        let projection = try mapped { try sharedBackup.prepare(nativeEncode(backup)) }
        // Decode every effect before any preference or coordinator is changed.
        let effects = try projection.effects.map { effect in
            guard ["preferences", "tmdb", "dandanplay"].contains(effect.target),
                  ["set", "remove"].contains(effect.operation),
                  effect.target != "preferences" || preferenceKeys[effect.field] != nil else {
                throw ConfigBackupError.invalidFormat("Unknown Core backup effect")
            }
            let value = try effect.value()
            let valid: Bool
            if effect.target == "tmdb" {
                switch effect.field {
                case "tmdb.apiKey", "tmdb.language": valid = value is String && effect.operation == "set"
                case "tmdb.preferText", "tmdb.replaceImages", "tmdb.showPlaceholders": valid = value is Bool && effect.operation == "set"
                case "tmdb.cacheDays": valid = value is NSNumber && effect.operation == "set"
                default: valid = false
                }
            } else if effect.target == "dandanplay" {
                valid = effect.field == "danmaku.dandanplayGatewayURL" && value is String && effect.operation == "set"
            } else if effect.operation == "remove" {
                valid = ["mirror.bangumiRootDomain", "mirror.tmdbAPIBaseURL", "mirror.tmdbImageBaseURL"].contains(effect.field)
            } else {
                let spec = preferenceSpecs.first { $0.field == effect.field }!
                switch spec.read {
                case .bool, .castBool: valid = value is Bool
                case .string: valid = value is String
                default: valid = value is NSNumber
                }
            }
            guard valid else { throw ConfigBackupError.invalidFormat("Invalid Core backup effect value") }
            return (effect, value)
        }
        for (effect, value) in effects {
            switch effect.target {
            case "tmdb":
                switch effect.field {
                case "tmdb.apiKey": tmdb.setAPIKey(value as! String)
                case "tmdb.language": tmdb.setLanguage(value as! String)
                case "tmdb.preferText": tmdb.setPreferText(value as! Bool)
                case "tmdb.replaceImages": tmdb.setReplaceImages(value as! Bool)
                case "tmdb.showPlaceholders": tmdb.setShowPlaceholders(value as! Bool)
                case "tmdb.cacheDays": tmdb.setCacheDays((value as! NSNumber).intValue)
                default: preconditionFailure("Invalid Core TMDB effect")
                }
            case "dandanplay":
                if var store = dandanplayStore { store.gatewayURLString = value as? String }
            default:
                let key = preferenceKeys[effect.field]!
                if effect.operation == "remove" { defaults.removeObject(forKey: key) }
                else { defaults.set(value, forKey: key) }
            }
        }
    }

    private enum PreferenceRead { case bool, integer, double, string, castBool, castInt, castDouble }
    private static let preferenceSpecs: [(field: String, key: String, read: PreferenceRead)] = [
        ("playback.skipIntro", SettingsKeys.skipIntro, .bool),
        ("playback.skipOutro", SettingsKeys.skipOutro, .bool),
        ("playback.outroRetentionSeconds", SettingsKeys.outroRetentionSeconds, .integer),
        ("playback.subtitleLanguage", SettingsKeys.subtitleLanguagePreference, .string),
        ("playback.lumaUpscaler", SettingsKeys.lumaUpscaler, .string),
        ("playback.subtitleStyleOverrides", SettingsKeys.subtitleStyleOverrides, .castBool),
        ("playback.subtitleAlignment", SettingsKeys.subtitleAlignment, .castInt),
        ("playback.subtitleMarginVertical", SettingsKeys.subtitleMarginVertical, .castInt),
        ("playback.subtitlePrimaryColor", SettingsKeys.subtitlePrimaryColor, .integer),
        ("playback.subtitleOutlineColor", SettingsKeys.subtitleOutlineColor, .integer),
        ("playback.subtitleOutlineWidth", SettingsKeys.subtitleOutlineWidth, .castDouble),
        ("playback.subtitleBold", SettingsKeys.subtitleBold, .castBool),
        ("playback.httpReadAheadMiB", SettingsKeys.httpReadAheadMiB, .integer),
        ("playback.httpBackBufferMiB", SettingsKeys.httpBackBufferMiB, .integer),
        ("danmaku.danmakuEnabled", SettingsKeys.danmakuEnabled, .bool),
        ("danmaku.opacity", SettingsKeys.danmakuOpacity, .double),
        ("danmaku.displayArea", SettingsKeys.danmakuDisplayArea, .double),
        ("danmaku.blockTop", SettingsKeys.danmakuBlockTop, .bool),
        ("danmaku.blockBottom", SettingsKeys.danmakuBlockBottom, .bool),
        ("danmaku.blockScroll", SettingsKeys.danmakuBlockScroll, .bool),
        ("danmaku.fontSize", SettingsKeys.danmakuFontSize, .double),
        ("danmaku.outlineWidth", SettingsKeys.danmakuOutlineWidth, .double),
        ("danmaku.shadowStyle", SettingsKeys.danmakuShadowStyle, .integer),
        ("danmaku.autoLoad", SettingsKeys.danmakuAutoLoad, .bool),
        ("general.bangumiEnabled", SettingsKeys.bangumiEnabled, .bool),
        ("general.moviepilotEnabled", SettingsKeys.moviepilotEnabled, .bool),
        ("general.homeSections", SettingsKeys.homeSections, .string),
        ("general.episodeSortAscending", SettingsKeys.episodeSortAscending, .bool),
        ("mirror.bangumiEnabled", SettingsKeys.bangumiMirrorEnabled, .castBool),
        ("mirror.bangumiRootDomain", SettingsKeys.bangumiMirrorRootDomain, .string),
        ("mirror.tmdbEnabled", SettingsKeys.tmdbMirrorEnabled, .castBool),
        ("mirror.tmdbAPIBaseURL", SettingsKeys.tmdbMirrorAPIBaseURL, .string),
        ("mirror.tmdbImageBaseURL", SettingsKeys.tmdbMirrorImageBaseURL, .string),
    ]
    private static var preferenceKeys: [String: String] {
        Dictionary(uniqueKeysWithValues: preferenceSpecs.map { ($0.field, $0.key) })
    }
    private static func preferenceFacts(in defaults: UserDefaults) -> [String: OcpSettingsBackup.Preference] {
        Dictionary(uniqueKeysWithValues: preferenceSpecs.map { spec in
            let raw = defaults.object(forKey: spec.key)
            let value: Any?
            switch spec.read {
            case .bool: value = defaults.bool(forKey: spec.key)
            case .integer: value = defaults.integer(forKey: spec.key)
            case .double: value = defaults.double(forKey: spec.key)
            case .string: value = defaults.string(forKey: spec.key)
            case .castBool: value = raw as? Bool
            case .castInt: value = raw as? Int
            case .castDouble: value = raw as? Double
            }
            return (spec.field, .init(present: raw != nil, value: value))
        })
    }

    // MARK: - 导出

    /// 抽取当前配置生成备份包。
    ///
    /// 取值遵循一条原则：**「没设过」与「设成了默认值」在导出时必须分得开**
    /// （三态字段保持 nil，见 `PlaybackBackupConfig`），否则导入端会把默认值
    /// 当成用户显式选择写下去，等于替用户改了样式。
    ///
    /// - Parameters:
    ///   - tmdb: TMDB 协调器（提供 Key 与语言策略）。
    ///   - dandanplayGatewayURL: 用户自定义的弹弹play 网关（**原始值**，
    ///     传 `DandanplaySettingsStore.gatewayURLString`；nil = 从没设过）。
    ///   - defaults: 偏好域（测试注入独立 suite；生产传 `.standard`）。
    ///   - deviceName: 覆盖设备名（nil = 取系统设备名）。
    ///   - appVersion: 覆盖版本号（nil = `AppVersion.currentShortVersion`）。
    static func nativeMakeBackup(
        tmdb: TMDbCoordinator,
        dandanplayGatewayURL: String? = nil,
        defaults: UserDefaults = .standard,
        deviceName: String? = nil,
        appVersion: String? = nil
    ) -> AppConfigBackup {
        let tmdbConfig = TMDbBackupConfig(
            apiKey: tmdb.rawAPIKey,
            // 语言与抓取策略都从协调器取（它已经读过了同一份 defaults，
            // 并做过「键缺失 = 默认」的处理），不要在这里重读一遍。
            language: tmdb.language,
            preferText: tmdb.preferText,
            replaceImages: tmdb.replaceImages,
            showPlaceholders: tmdb.showPlaceholders,
            cacheDays: tmdb.cacheDays
        )

        let playbackConfig = PlaybackBackupConfig(
            skipIntro: defaults.bool(forKey: SettingsKeys.skipIntro, default: true),
            skipOutro: defaults.bool(forKey: SettingsKeys.skipOutro, default: true),
            outroRetentionSeconds: outroRetentionSeconds(in: defaults),
            subtitleLanguage: subtitleLanguage(in: defaults),
            lumaUpscaler: lumaUpscaler(in: defaults),
            subtitleStyleOverrides: defaults.object(forKey: SettingsKeys.subtitleStyleOverrides) as? Bool,
            subtitleAlignment: defaults.object(forKey: SettingsKeys.subtitleAlignment) as? Int,
            subtitleMarginVertical: defaults.object(forKey: SettingsKeys.subtitleMarginVertical) as? Int,
            subtitlePrimaryColor: storedColor(in: defaults, key: SettingsKeys.subtitlePrimaryColor),
            subtitleOutlineColor: storedColor(in: defaults, key: SettingsKeys.subtitleOutlineColor),
            subtitleOutlineWidth: defaults.object(forKey: SettingsKeys.subtitleOutlineWidth) as? Double,
            subtitleBold: defaults.object(forKey: SettingsKeys.subtitleBold) as? Bool,
            httpReadAheadMiB: defaults.integer(forKey: SettingsKeys.httpReadAheadMiB),
            httpBackBufferMiB: defaults.integer(forKey: SettingsKeys.httpBackBufferMiB)
        )

        let danmakuConfig = DanmakuBackupConfig(
            danmakuEnabled: defaults.bool(forKey: SettingsKeys.danmakuEnabled, default: true),
            opacity: storedDouble(in: defaults, key: SettingsKeys.danmakuOpacity, fallback: 0.85),
            displayArea: storedDouble(in: defaults, key: SettingsKeys.danmakuDisplayArea, fallback: 0.75),
            blockTop: defaults.bool(forKey: SettingsKeys.danmakuBlockTop, default: false),
            blockBottom: defaults.bool(forKey: SettingsKeys.danmakuBlockBottom, default: false),
            blockScroll: defaults.bool(forKey: SettingsKeys.danmakuBlockScroll, default: false),
            fontSize: storedDouble(
                in: defaults, key: SettingsKeys.danmakuFontSize,
                fallback: PlaybackPreferences.danmakuBaseFontSize),
            outlineWidth: storedDouble(
                in: defaults, key: SettingsKeys.danmakuOutlineWidth,
                fallback: 2.0),
            shadowStyle: defaults.object(forKey: SettingsKeys.danmakuShadowStyle) != nil
                ? defaults.integer(forKey: SettingsKeys.danmakuShadowStyle)
                : 3,
            autoLoad: defaults.bool(forKey: SettingsKeys.danmakuAutoLoad, default: true),
            // 这里收的是**原始值**（nil = 从没设过），不是 `dandanplayGatewayURLString`
            // ——后者在未设置时会回落到内置公共网关，导出它等于把内置常量写进用户文件。
            dandanplayGatewayURL: dandanplayGatewayURL?.isEmpty == false ? dandanplayGatewayURL : nil
        )

        let generalConfig = GeneralBackupConfig(
            bangumiEnabled: defaults.bool(forKey: SettingsKeys.bangumiEnabled, default: true),
            moviepilotEnabled: defaults.bool(forKey: SettingsKeys.moviepilotEnabled, default: true),
            homeSections: defaults.string(forKey: SettingsKeys.homeSections),
            episodeSortAscending: defaults.bool(forKey: SettingsKeys.episodeSortAscending, default: true)
        )

        let mirrorConfig = MirrorBackupConfig(
            bangumiEnabled: defaults.object(forKey: SettingsKeys.bangumiMirrorEnabled) as? Bool ?? false,
            bangumiRootDomain: rawString(in: defaults, key: SettingsKeys.bangumiMirrorRootDomain),
            tmdbEnabled: defaults.object(forKey: SettingsKeys.tmdbMirrorEnabled) as? Bool ?? false,
            tmdbAPIBaseURL: rawString(in: defaults, key: SettingsKeys.tmdbMirrorAPIBaseURL),
            tmdbImageBaseURL: rawString(in: defaults, key: SettingsKeys.tmdbMirrorImageBaseURL)
        )

        return AppConfigBackup(
            formatVersion: formatVersion,
            exportedAt: Date(),
            appVersion: appVersion ?? AppVersion.currentShortVersion,
            deviceName: deviceName ?? currentDeviceName(),
            tmdb: tmdbConfig,
            playback: playbackConfig,
            danmaku: danmakuConfig,
            general: generalConfig,
            mirror: mirrorConfig
        )
    }

    // MARK: - 恢复

    /// 把备份写回系统。
    ///
    /// **只写文件里有的模块**：缺哪块就保持现状（老版本导出的文件、或用户只想搬
    /// 一部分时都不会被清空）。三态字段为 nil 时**不写**——「不设置」是用户的选择。
    static func nativeApplyBackup(
        _ backup: AppConfigBackup,
        tmdb: TMDbCoordinator,
        dandanplayStore: DandanplaySettingsStore? = nil,
        defaults: UserDefaults = .standard
    ) {
        if let config = backup.tmdb {
            // 空 Key 不清除现有 Key：备份里没有凭据 ≠ 用户想登出。
            if let key = config.apiKey, !key.isEmpty {
                tmdb.setAPIKey(key)
            }
            tmdb.setLanguage(config.language)
            tmdb.setPreferText(config.preferText)
            tmdb.setReplaceImages(config.replaceImages)
            tmdb.setShowPlaceholders(config.showPlaceholders)
            tmdb.setCacheDays(config.cacheDays)
        }

        if let config = backup.playback {
            defaults.set(config.skipIntro, forKey: SettingsKeys.skipIntro)
            defaults.set(config.skipOutro, forKey: SettingsKeys.skipOutro)
            defaults.set(config.outroRetentionSeconds, forKey: SettingsKeys.outroRetentionSeconds)
            // 枚举档位先校验再写：坏值写进去虽然会被 getter 兜住，但界面上会出现
            // 「设置页显示的值」与「实际生效的值」不一致（设置页读的是同一 key）。
            if SubtitleLanguagePreference(rawValue: config.subtitleLanguage) != nil {
                defaults.set(config.subtitleLanguage, forKey: SettingsKeys.subtitleLanguagePreference)
            }
            if PlaybackUpscalerMode(rawValue: config.lumaUpscaler) != nil {
                defaults.set(config.lumaUpscaler, forKey: SettingsKeys.lumaUpscaler)
            }
            defaults.set(config.httpReadAheadMiB, forKey: SettingsKeys.httpReadAheadMiB)
            defaults.set(config.httpBackBufferMiB, forKey: SettingsKeys.httpBackBufferMiB)

            // 字幕外观：nil = 备份里没有 = 保持现状。
            writeIfPresent(config.subtitleStyleOverrides, key: SettingsKeys.subtitleStyleOverrides, into: defaults)
            writeIfPresent(config.subtitleAlignment, key: SettingsKeys.subtitleAlignment, into: defaults)
            writeIfPresent(config.subtitleMarginVertical, key: SettingsKeys.subtitleMarginVertical, into: defaults)
            writeIfPresent(config.subtitlePrimaryColor, key: SettingsKeys.subtitlePrimaryColor, into: defaults)
            writeIfPresent(config.subtitleOutlineColor, key: SettingsKeys.subtitleOutlineColor, into: defaults)
            writeIfPresent(config.subtitleOutlineWidth, key: SettingsKeys.subtitleOutlineWidth, into: defaults)
            writeIfPresent(config.subtitleBold, key: SettingsKeys.subtitleBold, into: defaults)
        }

        if let config = backup.danmaku {
            defaults.set(config.danmakuEnabled, forKey: SettingsKeys.danmakuEnabled)
            defaults.set(config.opacity, forKey: SettingsKeys.danmakuOpacity)
            defaults.set(config.displayArea, forKey: SettingsKeys.danmakuDisplayArea)
            defaults.set(config.blockTop, forKey: SettingsKeys.danmakuBlockTop)
            defaults.set(config.blockBottom, forKey: SettingsKeys.danmakuBlockBottom)
            defaults.set(config.blockScroll, forKey: SettingsKeys.danmakuBlockScroll)
            defaults.set(config.fontSize, forKey: SettingsKeys.danmakuFontSize)
            writeIfPresent(config.outlineWidth, key: SettingsKeys.danmakuOutlineWidth, into: defaults)
            writeIfPresent(config.shadowStyle, key: SettingsKeys.danmakuShadowStyle, into: defaults)
            defaults.set(config.autoLoad, forKey: SettingsKeys.danmakuAutoLoad)

            // 只写网关地址，**不碰 API Key**：`apiKey` 的 getter 在未设置时回落到
            // 内置公共 Key，于是「读出来再写回去」会把内置常量变成用户显式设置
            // （将来换内置 Key 时这台设备就再也跟不上）；而 `updateGateway` 是整体
            // 赋值，备份里没有 Key 时会把目标设备上用户自有的 Key 抹掉。
            if let gateway = config.dandanplayGatewayURL, !gateway.isEmpty, let store = dandanplayStore {
                // 取一份 `var` 副本再写：`DandanplaySettingsStore` 是 struct，
                // 它的 setter 不是 `nonmutating`。写穿的是它内部持有的 `UserDefaults`
                // 引用，所以副本写下去就是真落盘（与设置页走同一个键）。
                var mutableStore = store
                mutableStore.gatewayURLString = gateway
            }
        }

        if let config = backup.mirror {
            // 整段覆盖（含清空）：镜像是一条线路的自洽描述，缺项时留旧值会让
            // 「开关开着、地址是上一台设备的」这种状态冒出来。
            defaults.set(config.bangumiEnabled, forKey: SettingsKeys.bangumiMirrorEnabled)
            writeOptionalString(config.bangumiRootDomain, key: SettingsKeys.bangumiMirrorRootDomain, into: defaults)
            defaults.set(config.tmdbEnabled, forKey: SettingsKeys.tmdbMirrorEnabled)
            writeOptionalString(config.tmdbAPIBaseURL, key: SettingsKeys.tmdbMirrorAPIBaseURL, into: defaults)
            writeOptionalString(config.tmdbImageBaseURL, key: SettingsKeys.tmdbMirrorImageBaseURL, into: defaults)
        }

        if let config = backup.general {
            defaults.set(config.bangumiEnabled, forKey: SettingsKeys.bangumiEnabled)
            defaults.set(config.moviepilotEnabled, forKey: SettingsKeys.moviepilotEnabled)
            defaults.set(config.episodeSortAscending, forKey: SettingsKeys.episodeSortAscending)
            if let sections = config.homeSections, !sections.isEmpty {
                defaults.set(sections, forKey: SettingsKeys.homeSections)
            }
        }
    }

    // MARK: - 小工具

    /// 只取「用户显式设过」的字符串：空串 / 全空白 = 没设过（导出成 nil）。
    private static func rawString(in defaults: UserDefaults, key: String) -> String? {
        guard let raw = defaults.string(forKey: key) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// nil = 清掉这个键（回到「没设过」= 官方），不保留目标设备上的旧值。
    private static func writeOptionalString(_ value: String?, key: String, into defaults: UserDefaults) {
        if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - 序列化

    /// 编码为可读 JSON（prettyPrinted + sortedKeys：用户可能想自己看一眼甚至手改）。
    ///
    /// `nonisolated`：纯函数，不该要求调用方在主 actor 上（`ConfigBackupDocument`
    /// 的 init 就是非隔离的）。
    ///
    /// 时间用 `.iso8601`（秒精度）：跨设备 / 跨地区都不会歧义。
    /// 代价是 `exportedAt` 亚秒部分会丢——这不影响任何功能，但**测试不能拿整个
    /// 结构体做往返相等断言**（见 `ConfigBackupTests`）。
    nonisolated static func nativeEncode(_ backup: AppConfigBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    nonisolated static func nativeDecode(_ data: Data) throws -> AppConfigBackup {
        guard !data.isEmpty else { throw ConfigBackupError.emptyData }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let backup = try decoder.decode(AppConfigBackup.self, from: data)
            guard backup.formatVersion <= formatVersion else {
                throw ConfigBackupError.unsupportedVersion(backup.formatVersion)
            }
            return backup
        } catch let error as ConfigBackupError {
            throw error
        } catch {
            // 非 OcPlayer 文件 / 被截断 / 手改坏了都落到这里：**宁可什么都不做**，
            // 也不要带着半个对象去覆盖用户设置。
            throw ConfigBackupError.invalidFormat(error.localizedDescription)
        }
    }

    /// 从文件读备份（处理沙盒授权与 iCloud / 第三方文件提供器的协调读取）。
    ///
    /// `fileImporter` 给回来的是**沙盒外**的 URL，不调
    /// `startAccessingSecurityScopedResource()` 读会直接失败——这是 iOS 上
    /// 「选得到文件但导入报错」的典型原因。
    nonisolated static func readBackup(from url: URL) throws -> AppConfigBackup {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            // 授权只解决访问权限；文件提供器可能还需要下载 / 提交最新内容。
            // 必须在协调器给出的 URL 上读取，并在整个读取结束后才释放授权。
            var coordinationError: NSError?
            var contents: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
                contents = Result { try readBackupContents(from: readableURL) }
            }
            if let coordinationError { throw coordinationError }
            guard let contents else { throw CocoaError(.fileReadUnknown) }
            return try decode(contents.get())
        } catch let error as ConfigBackupError {
            throw error
        } catch {
            throw ConfigBackupError.unreadableFile(error.localizedDescription)
        }
    }

    nonisolated private static func readBackupContents(from url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        // 额外读 1 字节区分「刚好上限」和「超限」，不依赖可能过时的文件大小元数据。
        while let chunk = try file.read(upToCount: min(64 * 1024, maximumImportBytes + 1 - data.count)),
              !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maximumImportBytes else { throw ConfigBackupError.fileTooLarge }
        }
        return data
    }

    // MARK: - 摘要

    nonisolated static func nativeSummary(of backup: AppConfigBackup) -> BackupSummary {
        let key = backup.tmdb?.apiKey ?? ""
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        return BackupSummary(
            hasTMDb: !key.isEmpty,
            tmdbKeyTail: key.isEmpty ? nil : "••••\(key.suffix(4))",
            tmdbLanguage: backup.tmdb?.language,
            hasPlayback: backup.playback != nil,
            hasDanmaku: backup.danmaku != nil,
            hasGeneral: backup.general != nil,
            hasMirror: backup.mirror != nil,
            bangumiMirrorRootDomain: backup.mirror?.bangumiEnabled == true ? normalizedNonEmpty(backup.mirror?.bangumiRootDomain) : nil,
            tmdbMirrorAPIBaseURL: backup.mirror?.tmdbEnabled == true ? normalizedNonEmpty(backup.mirror?.tmdbAPIBaseURL) : nil,
            tmdbMirrorImageBaseURL: backup.mirror?.tmdbEnabled == true ? normalizedNonEmpty(backup.mirror?.tmdbImageBaseURL) : nil,
            dandanplayGatewayURL: normalizedNonEmpty(backup.danmaku?.dandanplayGatewayURL),
            exportedAtFormatted: formatter.string(from: backup.exportedAt),
            deviceName: backup.deviceName
        )
    }

    nonisolated private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 建议文件名（扩展名由 `fileExporter` 按 contentType 补，这里带上便于分享预览）。
    nonisolated static func suggestedFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        // 固定格式串必须配固定 locale，否则某些区域会用本地数字符号渲染时间。
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "OcPlayer-配置备份-\(formatter.string(from: date)).json"
    }

    // MARK: - 取值辅助（与 PlaybackPreferences 的 getter 同语义）

    /// 三态字段：nil = 备份里没有这一项 = 不写（保持目标设备现状）。
    private static func writeIfPresent<T>(_ value: T?, key: String, into defaults: UserDefaults) {
        guard let value else { return }
        defaults.set(value, forKey: key)
    }

    /// 颜色按**整数**存（`UInt32` RGBA），不是字符串。
    /// 0 与越界值都表示「用户没设过」——与 `PlaybackPreferences.storedColor` 一致。
    private static func storedColor(in defaults: UserDefaults, key: String) -> UInt32? {
        guard defaults.object(forKey: key) != nil else { return nil }
        let value = defaults.integer(forKey: key)
        guard value > 0, value <= Int(UInt32.max) else { return nil }
        return UInt32(value)
    }

    /// 数值档位：键不存在才回 fallback（`double(forKey:)` 对缺失键返回 0，
    /// 而 0 在这里不是合法档位，直接用它会把「没设过」误报成 0）。
    private static func storedDouble(in defaults: UserDefaults, key: String, fallback: Double) -> Double {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.double(forKey: key)
    }

    private static func outroRetentionSeconds(in defaults: UserDefaults) -> Int {
        // 0 在这里是合法档位（不保留），所以必须先探存在性。
        guard defaults.object(forKey: SettingsKeys.outroRetentionSeconds) != nil else { return 10 }
        let stored = defaults.integer(forKey: SettingsKeys.outroRetentionSeconds)
        return PlaybackPreferences.outroRetentionOptionsSeconds.contains(stored) ? stored : 10
    }

    private static func subtitleLanguage(in defaults: UserDefaults) -> String {
        let fallback = SubtitleLanguagePreference.chineseSimplified.rawValue
        guard let raw = defaults.string(forKey: SettingsKeys.subtitleLanguagePreference),
              SubtitleLanguagePreference(rawValue: raw) != nil
        else { return fallback }
        return raw
    }

    private static func lumaUpscaler(in defaults: UserDefaults) -> String {
        let fallback = PlaybackUpscalerMode.off.rawValue
        guard let raw = defaults.string(forKey: SettingsKeys.lumaUpscaler),
              PlaybackUpscalerMode(rawValue: raw) != nil
        else { return fallback }
        return raw
    }

    private static func currentDeviceName() -> String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #elseif os(iOS)
        return UIDevice.current.name
        #else
        return "Apple Device"
        #endif
    }
}

/// 备份文件读取失败的原因。
///
/// 每种都给**用户能看懂**的话术：设置页直接把 `errorDescription` 显示出来，
/// 所以不要在这里暴露 `DecodingError` 的英文技术细节（它已经被包进 details）。
enum ConfigBackupError: LocalizedError, Equatable {
    case emptyData
    case fileTooLarge
    case invalidFormat(String)
    case unsupportedVersion(Int)
    case unreadableFile(String)

    var errorDescription: String? {
        switch self {
        case .emptyData:
            return "备份文件为空"
        case .fileTooLarge:
            return "备份文件过大，请选择 OcPlayer 导出的配置文件"
        case .invalidFormat:
            return "不是有效的 OcPlayer 配置文件（或文件已损坏）"
        case .unsupportedVersion(let version):
            return "备份版本 v\(version) 来自更新的 OcPlayer，请先升级本机 App 再导入"
        case .unreadableFile:
            return "无法读取该文件，请确认它还在原位置（iCloud 云盘里的文件可能需要先下载）"
        }
    }
}
