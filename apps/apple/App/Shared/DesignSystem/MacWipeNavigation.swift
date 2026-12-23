import AppDesignKit
import SwiftUI

// MARK: - 蒙版擦除几何（纯函数，可直接单测）

/// 擦除推进方向（四边随机：右→左、左→右、下→上、上→下）。
enum MaskWipeDirection: CaseIterable, Equatable, Sendable {
    /// 从右边缘扫向左边缘。
    case rightToLeft
    /// 从左边缘扫向右边缘。
    case leftToRight
    /// 从下边缘扫向上边缘。
    case bottomToTop
    /// 从上边缘扫向下边缘。
    case topToBottom

    /// 渐变起点（新页最先露出的那一侧）。
    var startPoint: UnitPoint {
        switch self {
        case .rightToLeft: .trailing
        case .leftToRight: .leading
        case .bottomToTop: .bottom
        case .topToBottom: .top
        }
    }

    /// 渐变终点（旧页最后被擦除的那一侧）。
    var endPoint: UnitPoint {
        switch self {
        case .rightToLeft: .leading
        case .leftToRight: .trailing
        case .bottomToTop: .top
        case .topToBottom: .bottom
        }
    }

    /// 沿当前方向的有效跨度（横向取宽、纵向取高）。
    func span(in size: CGSize) -> CGFloat {
        switch self {
        case .rightToLeft, .leftToRight: size.width
        case .bottomToTop, .topToBottom: size.height
        }
    }

    /// 随机选取一个与上次不同的方向，避免连续两次重复同一条边。
    static func random(excluding previous: Self?) -> Self {
        let candidates = allCases.filter { $0 != previous }
        return candidates.randomElement() ?? .rightToLeft
    }
}

/// 跨容器共享的随机方向选取器（路由栈与呈现式子页共用，避免连续两次撞边）。
@MainActor
enum MaskWipeDirectionPicker {
    private static var lastDirection: MaskWipeDirection?

    static func next() -> MaskWipeDirection {
        let picked = MaskWipeDirection.random(excluding: lastDirection)
        lastDirection = picked
        return picked
    }
}

/// 图层在本次擦除中的语义角色。
enum MaskWipePhaseRole: Equatable, Sendable {
    /// 退场旧页：`progress = 0` 全可见 → `progress = 1` 完全擦除。
    case outgoing
    /// 入场新页：`progress = 0` 全隐藏 → `progress = 1` 完整露出。
    case incoming
}

/// 沿擦除轴的线性蒙版单个色标（纯数据，便于验证边界值与互补和恒为 1）。
struct MaskWipeStop: Equatable {
    let opacity: Double
    let location: CGFloat
}

/// 互补柔边蒙版擦除的色标计算（统一支持左右与上下四个方向）。
///
/// 渐变轴沿 `direction.startPoint → direction.endPoint` 归一化到 `[0, 1]`：
/// - `u = 0` 是擦除起边（新页最先露出），`u = 1` 是对边（旧页最后被擦掉）；
/// - 对任意位置 `u ∈ [0, 1]`，`.incoming` 与 `.outgoing` 的 alpha 之和恒为 `1`；
/// - 两层全程零位移（`translate = 0`）、零缩放，透明页面共用底层整窗氛围图时无重影；
/// - `featherWidth > 0` 时边界为柔边羽化带；`featherWidth == 0` 退化为纯硬边。
enum MaskWipeGeometry {
    static func stops(
        progress: CGFloat,
        role: MaskWipePhaseRole,
        span: CGFloat,
        featherWidth: CGFloat
    ) -> [MaskWipeStop] {
        let p = min(max(progress, 0), 1)
        let s = max(span, 1)
        let f = max(0, min(featherWidth, s * 0.25))

        // 柔边带 [bandStart, bandEnd]（宽 f）沿 startPoint → endPoint 推进：
        // - p = 0：位于 [-f, 0]（incoming 全 0，outgoing 全 1）
        // - p = 1：位于 [s, s + f]（incoming 全 1，outgoing 全 0）
        let bandStart = -f + p * (s + f)
        let bandEnd = bandStart + f

        let incomingStops: [MaskWipeStop]
        if f <= 0.0001 {
            let split = min(max(bandStart / s, 0), 1)
            if split <= 0 {
                incomingStops = [
                    MaskWipeStop(opacity: 0, location: 0),
                    MaskWipeStop(opacity: 0, location: 1),
                ]
            } else if split >= 1 {
                incomingStops = [
                    MaskWipeStop(opacity: 1, location: 0),
                    MaskWipeStop(opacity: 1, location: 1),
                ]
            } else {
                incomingStops = [
                    MaskWipeStop(opacity: 1, location: 0),
                    MaskWipeStop(opacity: 1, location: split),
                    MaskWipeStop(opacity: 0, location: split),
                    MaskWipeStop(opacity: 0, location: 1),
                ]
            }
        } else {
            // incoming alpha(d) = clamp((bandEnd - d) / f, 0, 1)
            let alpha0 = Double(min(max(bandEnd / f, 0), 1))
            let alpha1 = Double(min(max((bandEnd - s) / f, 0), 1))
            var built: [MaskWipeStop] = [MaskWipeStop(opacity: alpha0, location: 0)]
            if bandStart > 0 && bandStart < s {
                built.append(MaskWipeStop(opacity: 1, location: bandStart / s))
            }
            if bandEnd > 0 && bandEnd < s {
                built.append(MaskWipeStop(opacity: 0, location: bandEnd / s))
            }
            built.append(MaskWipeStop(opacity: alpha1, location: 1))
            incomingStops = built
        }

        switch role {
        case .incoming:
            return incomingStops
        case .outgoing:
            return incomingStops.map { MaskWipeStop(opacity: 1 - $0.opacity, location: $0.location) }
        }
    }
}

// MARK: - 活跃导航页环境键（macOS 工具栏 / 搜索框隔离）

extension EnvironmentValues {
    /// 当前页面是否是 macOS 导航栈最顶层的活跃页面。
    ///
    /// macOS 用纯 SwiftUI `ZStack` 承载蒙版擦除栈，被盖住的下层页面必须保持挂载以保留
    /// 滚动位置与 `@State`，但只有最顶层页面可以向窗口工具栏贡献 `.toolbar`、
    /// `.searchable`、`.navigationTitle` 与 `.navigationSubtitle`。
    /// 默认 `true`（iOS、独立 sheet、预览均按活跃页正常渲染）。
    @Entry var isMacActiveNavigationPage: Bool = true
}

// MARK: - macOS 活跃页工具栏 / 搜索框 / 标题门控（不破坏视图结构身份）

private struct ActiveMacToolbarModifier<ToolbarBody: ToolbarContent>: ViewModifier {
    @Environment(\.isMacActiveNavigationPage) private var isActive
    let removingTitle: Bool
    /// 宿主页下面展开了 `appNavigationDestination` 呈现式子页时，撤下宿主自己的
    /// 返回键 / 标题工具项，只留子页那套（否则两个返回键会并排显示）。
    let isSuppressed: Bool
    @ToolbarContentBuilder let toolbarBody: () -> ToolbarBody

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            if isActive && !isSuppressed {
                if removingTitle {
                    Color.clear
                        .toolbar(removing: .title)
                        .toolbar(content: toolbarBody)
                } else {
                    Color.clear
                        .toolbar(content: toolbarBody)
                }
            }
        }
        #else
        if removingTitle {
            content
                .toolbar(removing: .title)
                .toolbar(content: toolbarBody)
        } else {
            content
                .toolbar(content: toolbarBody)
        }
        #endif
    }
}

private struct ActiveMacTitleRemovingModifier: ViewModifier {
    @Environment(\.isMacActiveNavigationPage) private var isActive

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            if isActive {
                Color.clear.toolbar(removing: .title)
            }
        }
        #else
        content.toolbar(removing: .title)
        #endif
    }
}

private struct ActiveMacNavigationTitleModifier: ViewModifier {
    @Environment(\.isMacActiveNavigationPage) private var isActive
    let title: String

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            if isActive {
                Color.clear.navigationTitle(title)
            }
        }
        #else
        content.navigationTitle(title)
        #endif
    }
}

private struct ActiveMacNavigationSubtitleModifier: ViewModifier {
    @Environment(\.isMacActiveNavigationPage) private var isActive
    let subtitle: String

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            if isActive {
                Color.clear.navigationSubtitle(subtitle)
            }
        }
        #else
        content
        #endif
    }
}

private struct ActiveMacSearchableModifier: ViewModifier {
    @Environment(\.isMacActiveNavigationPage) private var isActive
    @Binding var text: String
    let prompt: Text
    let onSubmit: (() -> Void)?

    func body(content: Content) -> some View {
        #if os(macOS)
        content.background {
            if isActive {
                if let onSubmit {
                    Color.clear
                        .searchable(text: $text, prompt: prompt)
                        .onSubmit(of: .search, onSubmit)
                } else {
                    Color.clear
                        .searchable(text: $text, prompt: prompt)
                }
            }
        }
        #else
        if let onSubmit {
            content
                .searchable(text: $text, prompt: prompt)
                .onSubmit(of: .search, onSubmit)
        } else {
            content
                .searchable(text: $text, prompt: prompt)
        }
        #endif
    }
}

extension View {
    /// 仅在当前页面为 macOS 栈顶活跃页时挂载工具栏内容（通过 `.background` 承载，
    /// 切换活跃态不改变主体视图的结构身份，滚动位置与 `@State` 完整保留）。iOS 直通原生 `.toolbar`。
    func activeMacToolbar<Content: ToolbarContent>(
        removingTitle: Bool = false,
        isSuppressed: Bool = false,
        @ToolbarContentBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(ActiveMacToolbarModifier(
            removingTitle: removingTitle,
            isSuppressed: isSuppressed,
            toolbarBody: content
        ))
    }

    /// 仅在当前页面为 macOS 栈顶活跃页时隐藏系统标题；iOS 直通 `.toolbar(removing: .title)`。
    func activeMacToolbarRemovingTitle() -> some View {
        modifier(ActiveMacTitleRemovingModifier())
    }

    /// 仅在当前页面为 macOS 栈顶活跃页时发布窗口标题；iOS 直通 `.navigationTitle`。
    func activeMacNavigationTitle(_ title: String) -> some View {
        modifier(ActiveMacNavigationTitleModifier(title: title))
    }

    /// 仅在当前页面为 macOS 栈顶活跃页时发布窗口副标题；iOS 无操作。
    func activeMacNavigationSubtitle(_ subtitle: String) -> some View {
        modifier(ActiveMacNavigationSubtitleModifier(subtitle: subtitle))
    }

    /// 仅在当前页面为 macOS 栈顶活跃页时挂载搜索框（与可选回车提交回调）；iOS 直通原生 `.searchable`。
    func activeMacSearchable(
        text: Binding<String>,
        prompt: Text,
        onSubmit: (() -> Void)? = nil
    ) -> some View {
        modifier(ActiveMacSearchableModifier(text: text, prompt: prompt, onSubmit: onSubmit))
    }

    func activeMacSearchable(
        text: Binding<String>,
        prompt: String,
        onSubmit: (() -> Void)? = nil
    ) -> some View {
        modifier(ActiveMacSearchableModifier(text: text, prompt: Text(prompt), onSubmit: onSubmit))
    }
}

// MARK: - 柔边蒙版擦除修饰符

/// 页面在蒙版擦除容器中的可见角色。
enum WipeLayerRole: Equatable, Sendable {
    /// 静止显示（当前最顶层且不在转场中）。
    case visible
    /// 被盖住的静止下层（保活不合成、不拦截点击）。
    case hidden
    /// 参与当前转场，正在被擦除的旧页。
    case outgoing(MaskWipeDirection)
    /// 参与当前转场，正在露出的新页。
    case incoming(MaskWipeDirection)
}

/// 可动画的四向柔边蒙版擦除修饰符。
///
/// 始终保持 `.mask` 挂载在视图链中：静止态使用 `Rectangle().ignoresSafeArea()`，
/// macOS 26 SwiftUI 会将其完全优化掉（零额外离屏层、不隔离 Liquid Glass 采样），
/// 同时切换转场态不改变主体视图的结构身份，不丢失滚动位置与 `@State`。
private struct MaskWipeLayerModifier: ViewModifier, @MainActor Animatable {
    var progress: CGFloat
    var reversed: Bool = false
    let role: WipeLayerRole
    let featherWidth: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private var effectiveProgress: CGFloat {
        reversed ? (1 - progress) : progress
    }

    private var isHidden: Bool {
        role == .hidden
    }

    private var isInteractive: Bool {
        role == .visible
    }

    func body(content: Content) -> some View {
        content
            .opacity(isHidden ? 0 : 1)
            .allowsHitTesting(isInteractive)
            .accessibilityHidden(isHidden)
            .mask {
                switch role {
                case .visible, .hidden:
                    Rectangle()
                        .ignoresSafeArea()
                case .outgoing(let direction):
                    wipeGradient(direction: direction, phaseRole: .outgoing)
                case .incoming(let direction):
                    wipeGradient(direction: direction, phaseRole: .incoming)
                }
            }
    }

    private func wipeGradient(direction: MaskWipeDirection, phaseRole: MaskWipePhaseRole) -> some View {
        GeometryReader { proxy in
            let stops = MaskWipeGeometry.stops(
                progress: effectiveProgress,
                role: phaseRole,
                span: direction.span(in: proxy.size),
                featherWidth: featherWidth
            )
            LinearGradient(
                stops: stops.map {
                    Gradient.Stop(color: .black.opacity($0.opacity), location: $0.location)
                },
                startPoint: direction.startPoint,
                endPoint: direction.endPoint
            )
        }
        .ignoresSafeArea()
    }
}

extension View {
    /// 通用四向柔边蒙版擦除层修饰符：供导航栈、呈现式子页及详情页翻页复用。
    func maskWipeLayer(
        progress: CGFloat,
        reversed: Bool = false,
        role: WipeLayerRole,
        featherWidth: CGFloat = Motion.wipeFeatherWidth
    ) -> some View {
        modifier(MaskWipeLayerModifier(
            progress: progress,
            reversed: reversed,
            role: role,
            featherWidth: featherWidth
        ))
    }
}

#if os(macOS)

// MARK: - macOS 共享路由栈（蒙版擦除容器）

/// 栈根分区帧身份：切换顶栏分区（首页 / 观影 / 设置）时旧分区留在原地作为退场层，
/// 新分区作为入场层，与路由 push/pop 共用同一套四边随机柔边蒙版擦除。
private struct MacRootFrame<Section: Equatable>: Identifiable {
    let id: UUID
    let section: Section
}

/// 栈帧身份：同一 `Route`（例如详情 → 相似影片 → 同部影片）在栈中出现多次时各自独立。
private struct MacStackFrame<Route: Equatable>: Identifiable {
    let id: UUID
    let route: Route
}

/// 导航栈完整状态快照：将 `section` 与 `path` 合并为单次变更信号，避免切分区同时
/// 改路径时两个 `onChange` 竞态。
private struct MacStackSnapshot<Section: Equatable, Route: Equatable>: Equatable {
    let section: Section
    let path: [Route]
}

/// 正在进行的单次擦除转场快照。
private struct MacActiveWipe: Equatable {
    let token: UUID
    let direction: MaskWipeDirection
    /// 正在退场的旧页帧 ID（栈根分区帧或路由帧）。
    let outgoingID: UUID
    /// 正在入场的新页帧 ID（栈根分区帧或路由帧）。
    let incomingID: UUID
}

/// macOS 专用蒙版擦除导航栈：替代系统 `NavigationStack`，为顶栏分区切换与全部
/// push/pop 路由提供两层零位移、四边随机方向、柔边羽化的互补蒙版擦除转场。
///
/// - **滚动位置与状态保活**：已推入的底层页面保留在同一 `ForEach` 分支中，push/pop
///   不会重建下层视图；pop 或切换分区时被弹出的旧页帧也原地保留直到擦除完成再卸载，
///   避免退出动画中途重载图片或丢失滚动位置。
/// - **工具栏隔离**：`isMacActiveNavigationPage` 只在当前语义栈顶为 `true`，下层与退场页
///   自动让出窗口工具栏、搜索框与标题。
struct MacWipeNavigationStack<Route: Equatable, Section: Equatable, Root: View, Destination: View>: View {
    let path: [Route]
    let section: Section
    var featherWidth: CGFloat = Motion.wipeFeatherWidth
    @ViewBuilder let root: (Section) -> Root
    @ViewBuilder let destination: (Route) -> Destination

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isMacActiveNavigationPage) private var isParentActive

    @State private var rootFrame: MacRootFrame<Section>
    @State private var exitingRoot: MacRootFrame<Section>?
    @State private var frames: [MacStackFrame<Route>] = []
    @State private var exitingFrame: MacStackFrame<Route>?
    @State private var activeWipe: MacActiveWipe?
    @State private var wipeProgress: CGFloat = 1
    @State private var cleanupTask: Task<Void, Never>?

    init(
        path: [Route],
        section: Section,
        featherWidth: CGFloat = Motion.wipeFeatherWidth,
        @ViewBuilder root: @escaping (Section) -> Root,
        @ViewBuilder destination: @escaping (Route) -> Destination
    ) {
        self.path = path
        self.section = section
        self.featherWidth = featherWidth
        self.root = root
        self.destination = destination
        // 首次挂载以当前分区为根帧种子，后续变更由 onChange(of: MacStackSnapshot) 同步。
        _rootFrame = State(initialValue: MacRootFrame(id: UUID(), section: section))
    }

    /// 渲染分区根列表：切换分区擦除期间保留旧分区帧，避免退场中途重建。
    private var renderedRoots: [MacRootFrame<Section>] {
        if let exitingRoot {
            return [exitingRoot, rootFrame]
        }
        return [rootFrame]
    }

    /// 渲染帧列表：pop 或跨分区跳转擦除期间将退场帧原地保留在末尾，避免视图身份迁移导致重载。
    private var renderedFrames: [MacStackFrame<Route>] {
        if let exitingFrame {
            return frames + [exitingFrame]
        }
        return frames
    }

    var body: some View {
        ZStack {
            ForEach(renderedRoots) { item in
                root(item.section)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.isMacActiveNavigationPage, isParentActive && frames.isEmpty && rootFrame.id == item.id)
                    .modifier(MaskWipeLayerModifier(
                        progress: wipeProgress,
                        role: role(for: item.id),
                        featherWidth: featherWidth
                    ))
            }

            ForEach(renderedFrames) { frame in
                destination(frame.route)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.isMacActiveNavigationPage, isParentActive && frames.last?.id == frame.id)
                    .modifier(MaskWipeLayerModifier(
                        progress: wipeProgress,
                        role: role(for: frame.id),
                        featherWidth: featherWidth
                    ))
            }
        }
        .onAppear {
            if rootFrame.section != section {
                rootFrame = MacRootFrame(id: UUID(), section: section)
            }
            if frames.isEmpty && !path.isEmpty {
                frames = path.map { MacStackFrame(id: UUID(), route: $0) }
            }
        }
        .onChange(of: MacStackSnapshot(section: section, path: path)) { _, newSnapshot in
            syncState(to: newSnapshot)
        }
        .onDisappear {
            cleanupTask?.cancel()
            cleanupTask = nil
        }
    }

    private func role(for frameID: UUID) -> WipeLayerRole {
        if let wipe = activeWipe {
            if frameID == wipe.outgoingID {
                return .outgoing(wipe.direction)
            }
            if frameID == wipe.incomingID {
                return .incoming(wipe.direction)
            }
            return .hidden
        }
        let currentTopID = frames.last?.id ?? rootFrame.id
        return frameID == currentTopID ? .visible : .hidden
    }

    private func syncState(to snapshot: MacStackSnapshot<Section, Route>) {
        let oldRoot = rootFrame
        let oldFrames = frames
        let oldTopID = oldFrames.last?.id ?? oldRoot.id

        if snapshot.section != oldRoot.section {
            let newRoot = MacRootFrame(id: UUID(), section: snapshot.section)
            let nextFrames = snapshot.path.map { MacStackFrame(id: UUID(), route: $0) }
            let newTopID = nextFrames.last?.id ?? newRoot.id

            rootFrame = newRoot
            frames = nextFrames

            guard !reduceMotion else {
                cleanupTask?.cancel()
                cleanupTask = nil
                exitingRoot = nil
                exitingFrame = nil
                activeWipe = nil
                wipeProgress = 1
                return
            }

            if let oldTopFrame = oldFrames.last {
                exitingFrame = oldTopFrame
                exitingRoot = nil
            } else {
                exitingRoot = oldRoot
                exitingFrame = nil
            }
            startWipe(outgoingID: oldTopID, incomingID: newTopID)
            return
        }

        let oldCount = oldFrames.count
        let newCount = snapshot.path.count

        // 计算公共前缀，复用既有栈帧 UUID 以保活下层页面。
        var prefix = 0
        while prefix < oldCount && prefix < newCount && oldFrames[prefix].route == snapshot.path[prefix] {
            prefix += 1
        }
        if prefix == oldCount && prefix == newCount { return }

        var nextFrames = Array(oldFrames.prefix(prefix))
        if prefix < newCount {
            for route in snapshot.path[prefix...] {
                nextFrames.append(MacStackFrame(id: UUID(), route: route))
            }
        }

        let oldTop = oldFrames.last
        let newTopID = nextFrames.last?.id ?? oldRoot.id

        guard !reduceMotion else {
            cleanupTask?.cancel()
            cleanupTask = nil
            frames = nextFrames
            exitingRoot = nil
            exitingFrame = nil
            activeWipe = nil
            wipeProgress = 1
            return
        }

        frames = nextFrames
        exitingRoot = nil
        if let oldTop, !nextFrames.contains(where: { $0.id == oldTop.id }) {
            exitingFrame = oldTop
        } else {
            exitingFrame = nil
        }
        startWipe(outgoingID: oldTopID, incomingID: newTopID)
    }

    private func startWipe(outgoingID: UUID, incomingID: UUID) {
        let direction = MaskWipeDirectionPicker.next()
        let token = UUID()
        cleanupTask?.cancel()

        activeWipe = MacActiveWipe(
            token: token,
            direction: direction,
            outgoingID: outgoingID,
            incomingID: incomingID
        )

        // 先提交一帧 progress = 0 的起始态，再在下一拍驱动动画到 1，确保新挂载页面有 from-state。
        var noAnim = Transaction(animation: nil)
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            wipeProgress = 0
        }

        cleanupTask = Task { @MainActor in
            // 留出 1 帧让新挂载页面先以 progress = 0 完成首次布局与提交，
            // 避免同帧起播被 SwiftUI 合并成直接跳到 progress = 1。
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, activeWipe?.token == token else { return }
            // 以动画自己的完成回调收尾，而不是再睡一个「时长 + 缓冲」的固定时长：
            // 慢帧 / 主线程拥堵时不会在蒙版扫完之前提前撤掉退场层。
            withAnimation(Motion.wipe, completionCriteria: .logicallyComplete) {
                wipeProgress = 1
            } completion: {
                finishWipe(token: token)
            }
            // 看门狗兜底：若目标页在首帧挂载期间发生重排/切分支导致 SwiftUI 丢弃 completion 回调，
            // 在动画窗口结束后强制收尾，防止目标页停留在蒙版或不可交互状态。
            try? await Task.sleep(for: .seconds(Motion.wipeSeconds + 0.16))
            guard !Task.isCancelled else { return }
            finishWipe(token: token)
        }
    }

    private func finishWipe(token: UUID) {
        guard activeWipe?.token == token else { return }
        activeWipe = nil
        exitingRoot = nil
        exitingFrame = nil
        wipeProgress = 1
    }
}

// MARK: - macOS 呈现式叶子页（替代 navigationDestination(isPresented:)）

/// 上报当前活跃根页内是否存在已展开的呈现式子页（如「观影」根页打开观看记录 / 下载管理）。
///
/// 顶栏分区胶囊挂在 `MacWipeNavigationStack` 外层，仅凭 `app.path.isEmpty` 无法感知
/// 栈根内部由 `appNavigationDestination(isPresented:)` 展开的子页；通过此偏好键上行
/// 告知外壳撤下分区胶囊，避免与子页的返回键胶囊并排重叠。
struct MacHasPresentedDestinationKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// 顶栏分区胶囊可见性纯函数：仅在栈空且当前根页未展开呈现式子页时显示。
enum MacShellChromeVisibility {
    static func showsSectionBar(isPathEmpty: Bool, hasPresentedDestination: Bool) -> Bool {
        isPathEmpty && !hasPresentedDestination
    }
}

/// 为呈现式页面（管理服务器 / 开源许可证 / 下载管理 / 资源搜索 / 观看记录）提供
/// 与路由栈一致的四边随机柔边蒙版擦除转场。
private struct MacWipeDestinationModifier<Destination: View>: ViewModifier {
    @Binding var isPresented: Bool
    var featherWidth: CGFloat = Motion.wipeFeatherWidth
    @ViewBuilder let destination: () -> Destination

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isMacActiveNavigationPage) private var isParentActive

    @State private var isMounted = false
    @State private var activeTransition: (direction: MaskWipeDirection, presenting: Bool)?
    @State private var wipeProgress: CGFloat = 1
    @State private var wipeToken = UUID()
    @State private var cleanupTask: Task<Void, Never>?

    private var hostRole: WipeLayerRole {
        if let active = activeTransition {
            return active.presenting ? .outgoing(active.direction) : .incoming(active.direction)
        }
        return isPresented ? .hidden : .visible
    }

    private var destinationRole: WipeLayerRole {
        if let active = activeTransition {
            return active.presenting ? .incoming(active.direction) : .outgoing(active.direction)
        }
        return isPresented ? .visible : .hidden
    }

    func body(content: Content) -> some View {
        ZStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.isMacActiveNavigationPage, isParentActive && !isPresented)
                .modifier(MaskWipeLayerModifier(
                    progress: wipeProgress,
                    role: hostRole,
                    featherWidth: featherWidth
                ))

            if isMounted {
                destination()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.isMacActiveNavigationPage, isParentActive && isPresented)
                    .modifier(MaskWipeLayerModifier(
                        progress: wipeProgress,
                        role: destinationRole,
                        featherWidth: featherWidth
                    ))
            }
        }
        .onAppear {
            if isPresented {
                isMounted = true
                activeTransition = nil
                wipeProgress = 1
            }
        }
        .onChange(of: isPresented) { _, presented in
            handlePresentationChange(presented)
        }
        .onDisappear {
            cleanupTask?.cancel()
            cleanupTask = nil
        }
        // 使用 transformPreference 而非覆盖式 preference，确保同一宿主链式挂载多个
        // appNavigationDestination（如 MyHomeView 的下载管理 + 观看记录）时不会把内层
        // 已展开的 true 盖回 false。
        .transformPreference(MacHasPresentedDestinationKey.self) { hasPresented in
            if isParentActive && isPresented {
                hasPresented = true
            }
        }
    }

    private func handlePresentationChange(_ presented: Bool) {
        cleanupTask?.cancel()

        guard !reduceMotion else {
            isMounted = presented
            activeTransition = nil
            wipeProgress = 1
            return
        }

        let token = UUID()
        wipeToken = token

        if presented {
            isMounted = true
            activeTransition = (MaskWipeDirectionPicker.next(), true)
        } else {
            guard isMounted else {
                activeTransition = nil
                wipeProgress = 1
                return
            }
            activeTransition = (MaskWipeDirectionPicker.next(), false)
        }

        var noAnim = Transaction(animation: nil)
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            wipeProgress = 0
        }

        cleanupTask = Task { @MainActor in
            // 留出 1 帧让目标页以 progress = 0 提交首帧，再起播蒙版擦除。
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, wipeToken == token else { return }
            // 与栈内擦除一致：由动画完成回调收尾，避免掉帧时提前卸载目标页。
            withAnimation(Motion.wipe, completionCriteria: .logicallyComplete) {
                wipeProgress = 1
            } completion: {
                finishPresentationWipe(token: token)
            }
            try? await Task.sleep(for: .seconds(Motion.wipeSeconds + 0.16))
            guard !Task.isCancelled else { return }
            finishPresentationWipe(token: token)
        }
    }

    private func finishPresentationWipe(token: UUID) {
        guard wipeToken == token, activeTransition != nil else { return }
        activeTransition = nil
        wipeProgress = 1
        if !isPresented {
            isMounted = false
        }
    }
}

#endif

extension View {
    /// 跨平台呈现式子页入口：
    /// - iOS：原生 `navigationDestination(isPresented:)`（保留系统推入与交互式右滑返回）；
    /// - macOS：四边随机柔边蒙版擦除（与 `MacWipeNavigationStack` 同源节奏与方向池）。
    @ViewBuilder
    func appNavigationDestination<Destination: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        #if os(macOS)
        modifier(MacWipeDestinationModifier(isPresented: isPresented, destination: destination))
        #else
        navigationDestination(isPresented: isPresented, destination: destination)
        #endif
    }
}
