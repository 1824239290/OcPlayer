import SwiftUI

// MARK: - 设置段说明（ⓘ 弹出层）
//
// 设置页的卡片里只放控件与当前状态；解释性文案（怎么填、原理、取值建议、
// 边界条件）收进卡片标题旁的 ⓘ，点开再看。理由：这些说明长期贴在卡片里，
// 每进一次设置都要先扫过一大段灰字，真正要操作的控件反而被压到下面。
//
// 判据（与 `SettingsNote` 的注释同源）：
// * **会挡住操作或「为什么没生效」** → 仍用 `SettingsNote` / 告警，常驻卡片内；
// * **对用法有帮助、但不看也能上手** → 用这里的 `SettingsInfoItem`，挂到段上；
// * **看控件本身或当前状态就懂** → 直接不写。
//
// 只吃纯值（String），不 import 任何域模型——与设置页其它原语同一条铁律。

/// ⓘ 弹出层里的一条说明：可选的条目标题（对应控件名）+ 正文。
public struct SettingsInfoItem: Sendable {
    public let title: String?
    public let text: String

    public init(_ text: String) {
        self.title = nil
        self.text = text
    }

    public init(title: String, _ text: String) {
        self.title = title
        self.text = text
    }
}

/// 段标题行末尾的 ⓘ 按钮：点开弹出本段的说明。
public struct SettingsInfoButton: View {
    private let title: String
    private let items: [SettingsInfoItem]
    @State private var isPresented = false

    public init(title: String, items: [SettingsInfoItem]) {
        self.title = title
        self.items = items
    }

    public var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.footnote.weight(.medium))
                // 标题行直接压在氛围照片上：`secondary` 在中等亮度照片上会变淡，与段标题
                // 用高对比度前景色同一口径；iOS 热区按 HIG 抬到 44。
                .foregroundStyle(.primary.opacity(0.8))
                .frame(width: Self.hitTarget, height: Self.hitTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关于\(accessibilityTitle)的说明")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            SettingsInfoPopover(title: title, items: items)
        }
    }

    /// 无标题卡片的读屏名称：退到第一条说明的条目标题（如 anime-skip / 记住密码）。
    private var accessibilityTitle: String {
        if !title.isEmpty { return title }
        if let first = items.first?.title, !first.isEmpty { return first }
        return "本段"
    }

    #if os(iOS)
    private static let hitTarget: CGFloat = 44
    #else
    private static let hitTarget: CGFloat = 28
    #endif
}

/// ⓘ 弹出层内容：标题 + 逐条说明。
struct SettingsInfoPopover: View {
    let title: String
    let items: [SettingsInfoItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty {
                Text(title)
                    .font(.footnote.weight(.semibold))
            }

            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 2) {
                    if let itemTitle = item.title {
                        Text(itemTitle)
                            .font(.caption.weight(.semibold))
                    }
                    Text(item.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        #if os(iOS)
        // iPhone 上保持为气泡而不是整页 sheet，行为与 macOS 一致。
        .presentationCompactAdaptation(.popover)
        #endif
    }
}
