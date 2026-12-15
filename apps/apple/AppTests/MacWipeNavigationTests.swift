import AppDesignKit
@testable import OcPlayer
import XCTest

final class MacWipeNavigationTests: XCTestCase {

    /// 评估线性渐变色标在归一化位置 `u ∈ [0, 1]` 处的 alpha 值。
    private func sampleAlpha(stops: [MaskWipeStop], at u: CGFloat) -> Double {
        guard let first = stops.first, let last = stops.last else { return 0 }
        if u <= first.location { return first.opacity }
        if u >= last.location { return last.opacity }
        for index in 0..<(stops.count - 1) {
            let a = stops[index]
            let b = stops[index + 1]
            if u >= a.location && u <= b.location {
                let span = b.location - a.location
                if span <= 0.00001 { return b.opacity }
                let t = Double((u - a.location) / span)
                return a.opacity + (b.opacity - a.opacity) * t
            }
        }
        return last.opacity
    }

    func testOutgoingAndIncomingEndpointsSweepCleanly() {
        let span: CGFloat = 1200
        let feather: CGFloat = Motion.wipeFeatherWidth

        // progress = 0：旧页满屏可见，新页完全不可见。
        let startOut = MaskWipeGeometry.stops(
            progress: 0, role: .outgoing, span: span, featherWidth: feather)
        let startIn = MaskWipeGeometry.stops(
            progress: 0, role: .incoming, span: span, featherWidth: feather)
        XCTAssertEqual(sampleAlpha(stops: startOut, at: 0), 1, accuracy: 0.001)
        XCTAssertEqual(sampleAlpha(stops: startOut, at: 1), 1, accuracy: 0.001)
        XCTAssertEqual(sampleAlpha(stops: startIn, at: 0), 0, accuracy: 0.001)
        XCTAssertEqual(sampleAlpha(stops: startIn, at: 1), 0, accuracy: 0.001)

        // progress = 1：旧页完全擦除，新页满屏可见。
        let endOut = MaskWipeGeometry.stops(
            progress: 1, role: .outgoing, span: span, featherWidth: feather)
        let endIn = MaskWipeGeometry.stops(
            progress: 1, role: .incoming, span: span, featherWidth: feather)
        XCTAssertEqual(sampleAlpha(stops: endOut, at: 0), 0, accuracy: 0.001)
        XCTAssertEqual(sampleAlpha(stops: endOut, at: 1), 0, accuracy: 0.001)
        XCTAssertEqual(sampleAlpha(stops: endIn, at: 0), 1, accuracy: 0.001)
        XCTAssertEqual(sampleAlpha(stops: endIn, at: 1), 1, accuracy: 0.001)
    }

    func testOutgoingAndIncomingMasksAreStrictlyComplementaryAcrossSweep() {
        let spans: [CGFloat] = [800, 1280]
        let feathers: [CGFloat] = [0, 24, Motion.wipeFeatherWidth, 96]
        let progresses: [CGFloat] = [0, 0.02, 0.25, 0.5, 0.75, 0.98, 1]
        let samples: [CGFloat] = stride(from: CGFloat(0), through: 1, by: 0.05).map { $0 }

        for span in spans {
            for feather in feathers {
                for progress in progresses {
                    let outgoing = MaskWipeGeometry.stops(
                        progress: progress, role: .outgoing, span: span, featherWidth: feather)
                    let incoming = MaskWipeGeometry.stops(
                        progress: progress, role: .incoming, span: span, featherWidth: feather)
                    XCTAssertEqual(outgoing.count, incoming.count)
                    for u in samples {
                        let sum = sampleAlpha(stops: outgoing, at: u) + sampleAlpha(stops: incoming, at: u)
                        XCTAssertEqual(
                            sum, 1.0, accuracy: 0.001,
                            "互补蒙版在任意点之和必须恒为 1 (span=\(span), feather=\(feather), p=\(progress), u=\(u))"
                        )
                    }
                }
            }
        }
    }

    func testSoftFeatherMidpointProducesSmoothRamp() {
        let span: CGFloat = 1000
        let feather: CGFloat = 44
        let stops = MaskWipeGeometry.stops(
            progress: 0.5, role: .incoming, span: span, featherWidth: feather)

        XCTAssertEqual(stops.count, 4)
        let rampWidth = (stops[2].location - stops[1].location) * span
        XCTAssertEqual(rampWidth, feather, accuracy: 0.01)
        XCTAssertEqual(sampleAlpha(stops: stops, at: 0.5), 0.5, accuracy: 0.01)
    }

    func testDirectionGeometryCoversAllFourEdges() {
        let size = CGSize(width: 1280, height: 800)
        XCTAssertEqual(MaskWipeDirection.allCases.count, 4)
        XCTAssertEqual(MaskWipeDirection.rightToLeft.span(in: size), 1280)
        XCTAssertEqual(MaskWipeDirection.leftToRight.span(in: size), 1280)
        XCTAssertEqual(MaskWipeDirection.bottomToTop.span(in: size), 800)
        XCTAssertEqual(MaskWipeDirection.topToBottom.span(in: size), 800)
    }

    func testRandomDirectionNeverRepeatsImmediatelyPreviousEdge() {
        var previous: MaskWipeDirection?
        var seen: Set<MaskWipeDirection> = []
        for _ in 0..<40 {
            let next = MaskWipeDirection.random(excluding: previous)
            if let previous {
                XCTAssertNotEqual(next, previous, "连续两次随机方向不应撞边")
            }
            seen.insert(next)
            previous = next
        }
        XCTAssertGreaterThanOrEqual(seen.count, 3, "多次随机后应覆盖多个方向")
    }

    #if os(macOS)
    func testShellChromeHidesSectionBarWhenRootPresentsDestination() {
        XCTAssertTrue(
            MacShellChromeVisibility.showsSectionBar(isPathEmpty: true, hasPresentedDestination: false),
            "栈空且无呈现式子页时应显示顶栏分区胶囊"
        )
        XCTAssertFalse(
            MacShellChromeVisibility.showsSectionBar(isPathEmpty: true, hasPresentedDestination: true),
            "栈根展开观看记录/下载管理等呈现式子页时必须撤下分区胶囊，避免与返回键重叠"
        )
        XCTAssertFalse(
            MacShellChromeVisibility.showsSectionBar(isPathEmpty: false, hasPresentedDestination: false)
        )
        XCTAssertFalse(
            MacShellChromeVisibility.showsSectionBar(isPathEmpty: false, hasPresentedDestination: true)
        )

        var reduced = MacHasPresentedDestinationKey.defaultValue
        XCTAssertFalse(reduced)
        MacHasPresentedDestinationKey.reduce(value: &reduced) { true }
        XCTAssertTrue(reduced)
        MacHasPresentedDestinationKey.reduce(value: &reduced) { false }
        XCTAssertTrue(reduced, "多个兄弟/嵌套呈现点合并时，任一展开都必须保持 true")
    }
    #endif
}
