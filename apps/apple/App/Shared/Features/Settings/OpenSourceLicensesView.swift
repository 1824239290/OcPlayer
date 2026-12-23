import AppDesignKit
import Foundation
import SwiftUI

/// App 的 SwiftPM 依赖图或随 liberika 二进制分发的开源组件。
///
/// 版本固定的 SwiftPM 项目与 `Package.resolved` 对齐；liberika 及其原生依赖随包固定
/// （钉点见 `Config/Erika.version`），确切版本由随包 MANIFEST 给出。
struct OpenSourceComponent: Identifiable, Sendable {
    let id: String
    let name: String
    let version: String?
    let license: String
    let purpose: String
    let homepage: URL
    let licenseURL: URL
    let bundledLicensePaths: [String]
}

struct OpenSourceComponentGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let components: [OpenSourceComponent]
}

enum OpenSourceLicenseCatalog {
    static let groups: [OpenSourceComponentGroup] = [
        OpenSourceComponentGroup(
            id: "direct",
            title: "主要依赖",
            components: [
                component(
                    id: "erika",
                    name: "liberika",
                    license: "MPL-2.0",
                    purpose: "Rust 播放内核，负责音视频解码、字幕与弹幕渲染。随包固定版本（钉点见 Config/Erika.version）；确切版本见随包 MANIFEST。",
                    homepage: "https://github.com/AimesSoft/liberika",
                    licenseURL: "https://www.mozilla.org/MPL/2.0/",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/MANIFEST.txt",
                        "THIRD_PARTY_LICENSES/erika/LICENSE",
                        "THIRD_PARTY_LICENSES/erika/THIRD_PARTY_NOTICES.md",
                    ]
                ),
                component(
                    id: "jellyfin-sdk-swift",
                    name: "jellyfin-sdk-swift",
                    version: "3.0.0",
                    license: "MPL-2.0",
                    purpose: "Jellyfin 官方 Swift SDK，用于登录、媒体库浏览、PlaybackInfo 与播放进度上报。",
                    homepage: "https://github.com/jellyfin/jellyfin-sdk-swift",
                    licenseURL: "https://www.mozilla.org/MPL/2.0/",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/jellyfin-sdk-swift/LICENSE-MPL-2.0",
                    ]
                ),
                component(
                    id: "get",
                    name: "Get",
                    version: "2.2.1",
                    license: "MIT",
                    purpose: "jellyfin-sdk-swift 使用的 HTTP 客户端。",
                    homepage: "https://github.com/kean/Get",
                    licenseURL: "https://opensource.org/license/mit",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/Get/LICENSE",
                    ]
                ),
                component(
                    id: "grdb",
                    name: "GRDB.swift",
                    version: "7.11.1",
                    license: "MIT",
                    purpose: "BangumiKit 的本地 SQLite 层，缓存 Bangumi 收藏与章节进度。",
                    homepage: "https://github.com/groue/GRDB.swift",
                    licenseURL: "https://opensource.org/license/mit",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/GRDB.swift/LICENSE",
                    ]
                ),
                component(
                    id: "danmaku-renderkit",
                    name: "DanmakuKit（DanmakuRenderKit）",
                    version: "1.6.0",
                    license: "MIT",
                    purpose: "vendored 的弹幕渲染层（qyz777/DanmakuKit）：轨道模型「入轨时追击判定、入轨后不换轨」，取代 liberika 内核 DFM+ 弹幕子系统。",
                    homepage: "https://github.com/qyz777/DanmakuKit",
                    licenseURL: "https://opensource.org/license/mit",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/DanmakuRenderKit/LICENSE",
                        "THIRD_PARTY_LICENSES/DanmakuRenderKit/PROVENANCE.md",
                    ]
                ),
            ]
        ),
        OpenSourceComponentGroup(
            id: "community",
            title: "社区数据与服务",
            components: [
                component(
                    id: "jellyfin-server",
                    name: "Jellyfin",
                    license: "GPL-2.0（服务端）",
                    purpose: "开源媒体服务器。直连播放、媒体库、章节与 MediaSegments 片头识别等能力的数据来源。",
                    homepage: "https://jellyfin.org",
                    licenseURL: "https://github.com/jellyfin/jellyfin/blob/master/LICENSE",
                    bundledLicensePaths: []
                ),
                component(
                    id: "emby-server",
                    name: "Emby",
                    license: "专有（开放 API）",
                    purpose: "媒体服务器。登录探活自动识别 Emby 后走同套直连播放链路。",
                    homepage: "https://emby.media",
                    licenseURL: "https://dev.emby.media/",
                    bundledLicensePaths: []
                ),
                component(
                    id: "dandanplay",
                    name: "弹弹play",
                    license: "社区弹幕数据",
                    purpose: "弹幕数据源：番剧匹配（文件哈希 + 章节定位）与弹幕正文，经 OcPlay 网关接入。",
                    homepage: "https://www.dandanplay.com",
                    licenseURL: "https://github.com/kaedei/dandanplay-libraryindex",
                    bundledLicensePaths: []
                ),
                component(
                    id: "aniskip",
                    name: "AniSkip",
                    license: "社区贡献数据",
                    purpose: "社区提交并投票背书的片头/片尾区间标注（v0.1.7 起接入，为「跳过片头」的第二优先级识别源）。",
                    homepage: "https://api.aniskip.com/api-docs",
                    licenseURL: "https://api.aniskip.com/api-docs",
                    bundledLicensePaths: []
                ),
                component(
                    id: "anilist",
                    name: "AniList",
                    license: "社区 API",
                    purpose: "GraphQL API，用于 Jellyfin 条目到 MAL/AniList ID 的换算与标题搜索（AniSkip 只认 MAL ID，缺映射时经此补齐）。",
                    homepage: "https://anilist.co",
                    licenseURL: "https://docs.anilist.co",
                    bundledLicensePaths: []
                ),
                component(
                    id: "bangumi",
                    name: "Bangumi (bgm.tv)",
                    license: "社区 API",
                    purpose: "番剧条目、收藏与观看进度同步。",
                    homepage: "https://bgm.tv",
                    licenseURL: "https://github.com/bangumi/api",
                    bundledLicensePaths: []
                ),
                component(
                    id: "moviepilot",
                    name: "MoviePilot",
                    license: "GPL-3.0（服务端）",
                    purpose: "自建影视自动化服务端：订阅、搜索与资源下载编排（v3 API）。",
                    homepage: "https://github.com/jxxghp/MoviePilot",
                    licenseURL: "https://github.com/jxxghp/MoviePilot/blob/main/LICENSE",
                    bundledLicensePaths: []
                ),
                component(
                    id: "tmdb",
                    name: "The Movie Database (TMDB)",
                    license: "TMDB API 使用条款",
                    // TMDB 的条款要求**明确署名**，并声明未获认可。这段话是条款要求的
                    // 措辞，不要改写（设置页的 TMDB 区块也有一份简版）。
                    purpose: "元数据补全数据源：简介、评分、类型、演员与海报/背景图。"
                        + "本产品使用 TMDB API，但未获得 TMDB 认可或认证。",
                    homepage: "https://www.themoviedb.org",
                    licenseURL: "https://www.themoviedb.org/documentation/api/terms-of-use",
                    bundledLicensePaths: []
                ),
            ]
        ),
        OpenSourceComponentGroup(
            id: "swift-runtime",
            title: "SwiftPM 依赖",
            components: [
                component(
                    id: "swift-nio-transport-services",
                    name: "swift-nio-transport-services",
                    version: "1.28.0",
                    license: "Apache-2.0",
                    purpose: "Jellyfin 服务器发现所需的 Network.framework 传输实现。",
                    homepage: "https://github.com/apple/swift-nio-transport-services",
                    licenseURL: "https://www.apache.org/licenses/LICENSE-2.0",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/swift-nio-transport-services/LICENSE.txt",
                    ]
                ),
                component(
                    id: "swift-nio",
                    name: "swift-nio",
                    version: "2.101.3",
                    license: "Apache-2.0",
                    purpose: "swift-nio-transport-services 的事件循环、通道和网络基础类型。",
                    homepage: "https://github.com/apple/swift-nio",
                    licenseURL: "https://www.apache.org/licenses/LICENSE-2.0",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/swift-nio/LICENSE.txt",
                        "THIRD_PARTY_LICENSES/swiftpm/swift-nio/NOTICE.txt",
                    ]
                ),
                component(
                    id: "swift-atomics",
                    name: "swift-atomics",
                    version: "1.3.1",
                    license: "Apache-2.0",
                    purpose: "SwiftNIO 使用的原子操作类型。",
                    homepage: "https://github.com/apple/swift-atomics",
                    licenseURL: "https://www.apache.org/licenses/LICENSE-2.0",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/swift-atomics/LICENSE.txt",
                    ]
                ),
                component(
                    id: "swift-collections",
                    name: "swift-collections",
                    version: "1.6.0",
                    license: "Apache-2.0",
                    purpose: "SwiftNIO 使用的高效集合类型。",
                    homepage: "https://github.com/apple/swift-collections",
                    licenseURL: "https://www.apache.org/licenses/LICENSE-2.0",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/swift-collections/LICENSE.txt",
                    ]
                ),
                component(
                    id: "swift-system",
                    name: "swift-system",
                    version: "1.8.1",
                    license: "Apache-2.0",
                    purpose: "SwiftNIO 依赖图中的跨平台系统调用接口。",
                    homepage: "https://github.com/apple/swift-system",
                    licenseURL: "https://www.apache.org/licenses/LICENSE-2.0",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/swiftpm/swift-system/LICENSE.txt",
                    ]
                ),
            ]
        ),
        OpenSourceComponentGroup(
            id: "erika-runtime",
            title: "liberika 内置组件",
            components: [
                component(
                    id: "ffmpeg",
                    name: "FFmpeg",
                    license: "LGPL-3.0",
                    purpose: "音视频封装、解封装与编解码；liberika 使用禁用 GPL 组件的 LGPL profile 构建。",
                    homepage: "https://ffmpeg.org",
                    licenseURL: "https://www.gnu.org/licenses/lgpl-3.0.html",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.FFmpeg.md",
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.LGPL-3.0",
                    ]
                ),
                component(
                    id: "dav1d",
                    name: "dav1d",
                    license: "BSD-2-Clause",
                    purpose: "AV1 视频解码。",
                    homepage: "https://code.videolan.org/videolan/dav1d",
                    licenseURL: "https://opensource.org/license/bsd-2-clause",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.dav1d",
                    ]
                ),
                component(
                    id: "libass",
                    name: "libass",
                    license: "ISC",
                    purpose: "ASS/SSA 字幕排版与渲染。",
                    homepage: "https://github.com/libass/libass",
                    licenseURL: "https://opensource.org/license/isc-license-txt",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.libass",
                    ]
                ),
                component(
                    id: "freetype",
                    name: "FreeType",
                    license: "FTL",
                    purpose: "字体栅格化；当前构建采用 FreeType License。",
                    homepage: "https://freetype.org",
                    licenseURL: "https://freetype.org/license.html",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.FreeType",
                    ]
                ),
                component(
                    id: "harfbuzz",
                    name: "HarfBuzz",
                    license: "MIT (Old Style)",
                    purpose: "复杂文字塑形。",
                    homepage: "https://github.com/harfbuzz/harfbuzz",
                    licenseURL: "https://github.com/harfbuzz/harfbuzz/blob/main/COPYING",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.HarfBuzz",
                    ]
                ),
                component(
                    id: "fribidi",
                    name: "FriBidi",
                    license: "LGPL-2.1-or-later",
                    purpose: "双向文字排版。",
                    homepage: "https://github.com/fribidi/fribidi",
                    licenseURL: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.LGPL-2.1",
                    ]
                ),
                component(
                    id: "zlib",
                    name: "zlib",
                    license: "zlib",
                    purpose: "数据压缩与解压。",
                    homepage: "https://zlib.net",
                    licenseURL: "https://www.zlib.net/zlib_license.html",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.zlib",
                    ]
                ),
                component(
                    id: "soundtouch",
                    name: "SoundTouch",
                    license: "LGPL-2.1",
                    purpose: "变速播放时的音频时间伸缩。",
                    homepage: "https://www.surina.net/soundtouch/",
                    licenseURL: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.LGPL-2.1",
                    ]
                ),
                component(
                    id: "droid-sans-fallback",
                    name: "Droid Sans Fallback",
                    license: "Apache-2.0",
                    purpose: "liberika 内置的字幕回退字体。",
                    homepage: "https://android.googlesource.com/platform/frameworks/base/+/master/data/fonts/",
                    licenseURL: "https://www.apache.org/licenses/LICENSE-2.0",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/NOTICE.Droid-Sans-Fallback.md",
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.Apache-2.0",
                    ]
                ),
                component(
                    id: "artcnn",
                    name: "ArtCNN",
                    license: "MIT",
                    purpose: "liberika 内置的图像放大模型权重。",
                    homepage: "https://github.com/Artoriuz/ArtCNN",
                    licenseURL: "https://opensource.org/license/mit",
                    bundledLicensePaths: [
                        "THIRD_PARTY_LICENSES/erika/licenses/LICENSE.ArtCNN",
                    ]
                ),
            ]
        ),
    ]

    static let componentCount = groups.reduce(0) { $0 + $1.components.count }

    private static func component(
        id: String,
        name: String,
        version: String? = nil,
        license: String,
        purpose: String,
        homepage: String,
        licenseURL: String,
        bundledLicensePaths: [String]
    ) -> OpenSourceComponent {
        guard let homepageURL = URL(string: homepage),
              let resolvedLicenseURL = URL(string: licenseURL) else {
            preconditionFailure("Invalid open-source catalog URL for \(name)")
        }
        return OpenSourceComponent(
            id: id,
            name: name,
            version: version,
            license: license,
            purpose: purpose,
            homepage: homepageURL,
            licenseURL: resolvedLicenseURL,
            bundledLicensePaths: bundledLicensePaths
        )
    }
}

struct OpenSourceLicensesView: View {
    @Environment(AppModel.self) private var app
    @State private var selectedComponent: OpenSourceComponent?
    @State private var showComponent = false

    var body: some View {
        // 同 MoviePilotHomeView：`.appNavigationDestination(isPresented:)` 只传 Binding，
        // body 不读它的值就不会因 `showComponent` 变化而重算，`destination` 闭包会
        // 一直是旧快照（`selectedComponent == nil`）而呈现空视图。这里显式读一下登记依赖。
        let _ = selectedComponent
        let _ = showComponent
        List {
            Section {
                Text("OcPlayer 依赖与使用以下开源项目与社区服务。代码依赖随发布包附带许可证文本与 liberika 原生依赖通知；社区服务条目附项目主页与数据来源说明。")
                    .foregroundStyle(.secondary)
            }
            // **行底必须显式清空**：iOS 的 grouped `List` 行底是系统实色（
            // `scrollContentBackground(.hidden)` 只管列表底、管不到行底）。本页保留系统
            // `List` 承载（条目多、要沿用系统的行/箭头/导航），但行底留空，让氛围图从
            // 下面透上来——这是本页唯一的「玻璃语言」落点。
            // 2026-10-22 review 抓到的回归：旧口径是半透明白 0.30（`SettingsCardFill`），
            // 那套原语随设置页换承载一起退役时，这里漏补行底，iOS 上会退回系统实底。
            .listRowBackground(Color.clear)

            ForEach(OpenSourceLicenseCatalog.groups) { group in
                Section(group.title) {
                    ForEach(group.components) { component in
                        Button {
                            app.pushPresented {
                                selectedComponent = component
                                showComponent = true
                            }
                        } label: {
                            HStack {
                                OpenSourceComponentRow(component: component)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listRowBackground(Color.clear)
            }
        }
        // 本页是**条目列表**，保留系统 `List` 行（不套液态玻璃卡）；列表底透明。
        .scrollContentBackground(.hidden)
        // 本页是**呈现式叶子页**，不在 `appRouteView` 上，氛围底要单独挂。
        .pageAmbience(AmbienceTarget.sessionPool(app))
        .activeMacNavigationTitle("开源许可证")
        .appNavigationDestination(isPresented: $showComponent) {
            if let selectedComponent {
                OpenSourceLicenseDetailView(component: selectedComponent)
                    .appShellBackChrome(title: selectedComponent.name, presented: $showComponent)
            }
        }
        .coveredByPresented($showComponent)
    }
}

private struct OpenSourceComponentRow: View {
    let component: OpenSourceComponent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(component.name)
                if let version = component.version {
                    Text("版本 \(version)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 12)
            Text(component.license)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct OpenSourceLicenseDetailView: View {
    let component: OpenSourceComponent
    @Environment(AppModel.self) private var app
    @State private var bundledText: String?

    var body: some View {
        // 2026-10-22（B 方案）：设置页整体脱离 `Form`，改成 `ScrollView` + 玻璃卡片流
        // ——与 MoviePilot 下载页同一套承载；一段 = 一张 `SettingsGlassSection`。
        SettingsGlassPage {
            SettingsGlassSection("项目") {
                // 脱离 `Form` 后 `LabeledContent` 会左贴紧凑排 → 统一用 `KeyValueRow`。
                KeyValueRow(label: "名称", value: component.name)
                if let version = component.version {
                    SettingsGlassDivider()
                    KeyValueRow(label: "版本", value: version)
                }
                SettingsGlassDivider()
                KeyValueRow(label: "许可证", value: component.license)
                SettingsGlassDivider()
                // **例外（保留 `Link` 原样）**：`SettingsActionRow` 收的是闭包而不是
                // URL，`Link` 本身就是整行操作，原样放进卡内（行高由承载层给）。
                Link(destination: component.homepage) {
                    Label("项目主页", systemImage: "arrow.up.right.square")
                }
                SettingsGlassDivider()
                Link(destination: component.licenseURL) {
                    Label("许可证说明", systemImage: "doc.text")
                }
            }

            SettingsGlassSection("用途") {
                Text(component.purpose)
                    .textSelection(.enabled)
            }

            if let bundledText {
                SettingsGlassSection("随包许可证文本") {
                    Text(bundledText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        // 本页是从「开源许可证」列表呈现的深层页（不在 `Route`
        // 上），氛围底同样要单独挂。
        .pageAmbience(AmbienceTarget.sessionPool(app))
        .activeMacNavigationTitle(component.name)
        .task(id: component.id) {
            bundledText = BundledLicenseText.load(paths: component.bundledLicensePaths)
        }
    }
}

private enum BundledLicenseText {
    static func load(paths: [String], bundle: Bundle = .main) -> String? {
        guard let resourceURL = bundle.resourceURL else { return nil }

        let texts = paths.compactMap { relativePath -> String? in
            let fileURL = resourceURL.appendingPathComponent(relativePath)
            guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
                return nil
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !texts.isEmpty else { return nil }
        return texts.joined(separator: "\n\n---\n\n")
    }
}
