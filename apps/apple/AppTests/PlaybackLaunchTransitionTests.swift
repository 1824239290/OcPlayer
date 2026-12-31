import CoreModel
import Foundation
import XCTest

@testable import OcPlayer

final class PlaybackLaunchTransitionTests: XCTestCase {

    func testCardOriginRejectsDegenerateRectAndFallsBackToBackdrop() {
        let url = URL(string: "https://example.com/still.jpg")
        let zeroOrigin = PlaybackLaunchOrigin.card(
            rect: .zero,
            cornerRadius: 12,
            artwork: (url, "Bearer tok")
        )
        XCTAssertNil(zeroOrigin.sourceRect)
        XCTAssertFalse(zeroOrigin.isCardZoom)
        XCTAssertEqual(zeroOrigin.artworkURL, url)
        XCTAssertEqual(zeroOrigin.artworkAuthHeader, "Bearer tok")

        let tinyOrigin = PlaybackLaunchOrigin.card(
            rect: CGRect(x: 10, y: 10, width: 10, height: 10),
            cornerRadius: 12,
            artwork: (url, nil)
        )
        XCTAssertNil(tinyOrigin.sourceRect)

        let nanOrigin = PlaybackLaunchOrigin.card(
            rect: CGRect(x: CGFloat.nan, y: 10, width: 160, height: 90),
            cornerRadius: 12,
            artwork: (url, nil)
        )
        XCTAssertNil(nanOrigin.sourceRect)
    }

    func testClampedCardRectValidatesVisibilityRatio() {
        let viewport = CGSize(width: 1280, height: 720)

        // 完全在视窗内 → 保留原位矩形
        let inside = CGRect(x: 120, y: 500, width: 160, height: 90)
        XCTAssertEqual(PlaybackLaunchTiming.clampedCardRect(inside, in: viewport), inside)

        // 滚出屏幕外（横向滚动列表常见）→ 降级 nil，不从屏外飞入
        let offscreen = CGRect(x: -220, y: 500, width: 160, height: 90)
        XCTAssertNil(PlaybackLaunchTiming.clampedCardRect(offscreen, in: viewport))

        // 边缘只露出不到 25% 面积 → 降级 nil
        let barelyVisible = CGRect(x: 1260, y: 500, width: 160, height: 90)
        XCTAssertNil(PlaybackLaunchTiming.clampedCardRect(barelyVisible, in: viewport))

        // 露出超过 25% 面积 → 仍可从该卡片放大
        let halfVisible = CGRect(x: 1200, y: 500, width: 160, height: 90)
        XCTAssertEqual(PlaybackLaunchTiming.clampedCardRect(halfVisible, in: viewport), halfVisible)
    }

    func testMinimumHoldRespectsOriginAndReduceMotion() {
        let cardOrigin = PlaybackLaunchOrigin.card(
            rect: CGRect(x: 80, y: 480, width: 160, height: 90),
            cornerRadius: 12,
            artwork: (URL(string: "https://example.com/still.jpg"), nil)
        )
        let backdropOrigin = PlaybackLaunchOrigin.backdrop(
            artwork: (URL(string: "https://example.com/backdrop.jpg"), nil)
        )

        XCTAssertEqual(
            PlaybackLaunchTiming.minimumHold(for: cardOrigin, reduceMotion: false),
            PlaybackLaunchTiming.cardZoomMinimumHold
        )
        XCTAssertEqual(
            PlaybackLaunchTiming.minimumHold(for: cardOrigin, reduceMotion: true),
            .zero
        )
        XCTAssertEqual(
            PlaybackLaunchTiming.minimumHold(for: backdropOrigin, reduceMotion: false),
            .zero
        )
        XCTAssertEqual(
            PlaybackLaunchTiming.minimumHold(for: nil, reduceMotion: false),
            .zero
        )
    }

    func testPollIntervalFastDuringStartupThenRelaxes() {
        XCTAssertEqual(
            PlaybackLaunchTiming.pollInterval(elapsed: .milliseconds(100)),
            PlaybackLaunchTiming.fastPollInterval
        )
        XCTAssertEqual(
            PlaybackLaunchTiming.pollInterval(elapsed: .seconds(1)),
            PlaybackLaunchTiming.fastPollInterval
        )
        XCTAssertEqual(
            PlaybackLaunchTiming.pollInterval(elapsed: .seconds(2)),
            PlaybackLaunchTiming.steadyPollInterval
        )
        XCTAssertEqual(
            PlaybackLaunchTiming.pollInterval(elapsed: .seconds(10)),
            PlaybackLaunchTiming.steadyPollInterval
        )
    }

    @MainActor
    func testSelectedAnchorRegistryPrefersVisibleSlotAndIgnoresOffscreen() {
        let registry = SelectedLaunchAnchorRegistry()
        let viewport = CGSize(width: 1280, height: 720)
        let url = URL(string: "https://example.com/ep1.jpg")

        registry.update(
            slotKey: "art",
            itemID: "ep-1",
            rect: CGRect(x: 60, y: 560, width: 160, height: 90),
            cornerRadius: 12,
            artwork: (url, nil)
        )
        registry.update(
            slotKey: "body",
            itemID: "ep-1",
            rect: CGRect(x: -400, y: 300, width: 220, height: 124),
            cornerRadius: 12,
            artwork: (url, nil)
        )

        // 首屏优先命中 art 槽位
        let artOrigin = registry.bestOrigin(for: "ep-1", preferredSlot: "art", viewportSize: viewport)
        XCTAssertEqual(artOrigin?.sourceRect, CGRect(x: 60, y: 560, width: 160, height: 90))

        // body 槽位已滚出屏外时，回退到可见的 art 槽位
        let fallbackOrigin = registry.bestOrigin(for: "ep-1", preferredSlot: "body", viewportSize: viewport)
        XCTAssertEqual(fallbackOrigin?.sourceRect, CGRect(x: 60, y: 560, width: 160, height: 90))

        // 不匹配的条目不误用别人的卡片坐标
        XCTAssertNil(registry.bestOrigin(for: "ep-2", preferredSlot: "art", viewportSize: viewport))
    }

    @MainActor
    func testAppModelSuppressesCardZoomWhenPlayerAlreadyPresented() {
        let app = AppModel()
        let item = MediaItem(
            id: "ep-2",
            name: "第 2 话",
            kind: .episode
        )
        let cardOrigin = PlaybackLaunchOrigin.card(
            rect: CGRect(x: 80, y: 480, width: 160, height: 90),
            cornerRadius: 12,
            artwork: (URL(string: "https://example.com/ep2.jpg"), nil)
        )

        // 模拟已在播放上一集
        app.presentedPlayer = PlaybackRequest(title: "第 1 话", uri: "/tmp/ep1.mkv")
        app.play(item, resumeSeconds: 0, launchOrigin: cardOrigin)

        // 播中切集/连播不跑卡片全屏放大
        XCTAssertNil(app.playbackLaunchOrigin)
        app.cancelPlaybackOpen()
        XCTAssertNil(app.playbackPreparation)
        XCTAssertNil(app.playbackLaunchOrigin)
    }
}
