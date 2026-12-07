import CoreModel
import Foundation
import JellyfinKit
import MetadataKit

#if os(iOS)
import UIKit
#endif

/// 详情页头图画幅方向：桌面端与 iPad 宽屏使用横版剧照，iPhone 竖屏使用竖版海报。
enum DetailHeroOrientation: Hashable, Sendable {
    case landscape
    case portrait

    /// 当前设备的默认详情头图画幅（详情页与点击预取共用同一判定点）。
    @MainActor
    static var currentDeviceDefault: Self {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? .portrait : .landscape
        #else
        .landscape
        #endif
    }
}

/// 点击预取和详情解析共享的来源策略。合集成员兜底仍由详情模型在成员落地后处理。
enum DetailBackdropSource {
    /// 按画幅方向解析详情页头图：
    /// - `.landscape`：横版剧照（TMDB `backdropPath` / 服务端 `Backdrop`）；
    /// - `.portrait`：竖版海报（TMDB 无字竖版海报 → 常规竖版海报 / 服务端 `Primary`），
    ///   均不可用时回落横版剧照。
    static func resolve(
        item: MediaItem,
        server: (any MediaServer)?,
        overlay: TMDbOverlay?,
        policy: TMDbImagePolicy,
        width: Int,
        orientation: DetailHeroOrientation = .landscape
    ) -> BackdropSourceLatch.Target {
        if orientation == .portrait {
            let portrait = resolvePortrait(
                item: item, server: server, overlay: overlay, policy: policy, width: width
            )
            if portrait.url != nil { return portrait }
        }
        return resolveLandscape(
            item: item, server: server, overlay: overlay, policy: policy, width: width
        )
    }

    static func resolvePortrait(
        item: MediaItem,
        server: (any MediaServer)?,
        overlay: TMDbOverlay?,
        policy: TMDbImagePolicy,
        width: Int
    ) -> BackdropSourceLatch.Target {
        let serverTarget = item.imageTarget(server, kind: .primary, width: width)
        let url = DisplayMetadata.portraitHeroURL(
            serverPosterURL: serverTarget.url, overlay: overlay,
            requestedWidth: width, policy: policy
        )
        return makeTarget(url: url, serverTarget: serverTarget, server: server)
    }

    static func resolveLandscape(
        item: MediaItem,
        server: (any MediaServer)?,
        overlay: TMDbOverlay?,
        policy: TMDbImagePolicy,
        width: Int
    ) -> BackdropSourceLatch.Target {
        let serverTarget = item.imageTarget(server, kind: .backdrop, width: width)
        let url = DisplayMetadata.backdropURL(
            serverURL: serverTarget.url, overlay: overlay,
            requestedWidth: width, policy: policy
        )
        return makeTarget(url: url, serverTarget: serverTarget, server: server)
    }

    private static func makeTarget(
        url: URL?,
        serverTarget: (url: URL?, authHeader: String?),
        server: (any MediaServer)?
    ) -> BackdropSourceLatch.Target {
        let isTMDb = url.map { DisplayMetadata.isTMDbImage($0) } == true
        return BackdropSourceLatch.Target(
            url: url,
            authHeader: isTMDb ? nil : serverTarget.authHeader,
            cacheScope: isTMDb ? nil : server?.profile.imageCacheScope
        )
    }
}
