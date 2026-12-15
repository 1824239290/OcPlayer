import AppDesignKit
import BangumiKit
import SwiftUI

/// 个人主页：头像/昵称/签名 + 按条目类型的收藏分区（chips 计数 + 横向条）。
struct BangumiProfileView: View {
    @Environment(BangumiCoordinator.self) private var bangumi
    @Environment(AppModel.self) private var app
    @Environment(\.contentLeading) private var contentLeading

    var body: some View {
        Group {
            if let profile = bangumi.profile {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ProfileHeader(profile: profile)
                        ForEach(BangumiSubjectType.allTypes) { type in
                            CollectionSection(subjectType: type)
                        }
                    }
                    .padding(.horizontal, contentLeading)
                    .padding(.vertical, 20)
                }
                .activeMacNavigationTitle("我的")
                .activeMacToolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await bangumi.signOut() }
                        } label: {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                        .help("退出 Bangumi 登录")
                        .accessibilityLabel("退出 Bangumi 登录")
                    }
                }
            } else {
                BangumiLoginView()
                    .activeMacNavigationTitle("我的")
            }
        }
    }
}

/// 用户信息头：头像 + 昵称 + @username + 签名。
private struct ProfileHeader: View {
    let profile: BangumiProfile

    var body: some View {
        HStack(spacing: 14) {
            RemoteImage(url: avatarURL, authHeader: nil, maxPixelSize: 240)
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 4) {
                Text(profile.name)
                    .font(.title2.weight(.semibold))
                Text("@\(profile.username)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if !profile.sign.isEmpty {
                    Text(profile.sign)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
        }
    }

    private var avatarURL: URL? {
        guard let avatar = profile.avatar?.large else { return nil }
        return URL(string: BangumiURL.imageURLString(from: avatar))
    }
}

/// 一个条目类型的收藏分区：标题 + chips + 横向条。
private struct CollectionSection: View {
    let subjectType: BangumiSubjectType

    @Environment(BangumiCoordinator.self) private var bangumi
    @Environment(AppModel.self) private var app
    @State private var counts: [BangumiCollectionType: Int] = [:]
    @State private var selected: BangumiCollectionType = .collect
    @State private var subjects: [BangumiSubjectDTO] = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var hasInitializedSelection = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                app.openBangumiCollectionList(subjectType)
            } label: {
                HStack {
                    Text("我的\(subjectType.description)")
                        .font(.headline)
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)

            chips

            if let loadError, loaded {
                HStack(spacing: 8) {
                    Text(loadError)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Button(UIStrings.retry) {
                        Task { await load() }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
                .padding(.vertical, 6)
            } else if subjects.isEmpty {
                if loaded {
                    Text("暂无收藏")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 6)
                } else {
                    ProgressView().controlSize(.small).padding(.vertical, 6)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(subjects) { subject in
                            DetailTransitionCard(list: "bangumi.profile", position: String(subject.id), action: { source in app.openBangumiSubject(id: subject.id, source: source) }) { open in
                                Button {
                                    open()
                                } label: {
                                    CollectionTile(subject: subject)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .id(selected)
                .transition(.section)
            }
        }
        .motion(Motion.standard, value: selected)
        .animation(Motion.standard, value: subjects.count)
        .task(id: "\(subjectType.rawValue)-\(selected.rawValue)") {
            await load()
        }
    }

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(BangumiCollectionType.allTypes()) { type in
                let count = counts[type, default: 0]
                Button {
                    guard selected != type else { return }
                    selected = type
                } label: {
                    Text("\(type.description(subjectType))(\(count))")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            selected == type ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.clear),
                            in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func load() async {
        loadError = nil
        do {
            counts = try await bangumi.context.fetchCollectionCounts(subjectType: subjectType)
        } catch {
            // 计数拉失败不挡列表，但要有痕迹（原先静默，看起来像「暂无收藏」）。
            loadError = (error as? BangumiError)?.userMessage ?? "\(error)"
        }
        // 首次加载时默认选中「在看」，其次「看过」（有数据的类型优先）。用户手动切换后不再覆盖。
        if !hasInitializedSelection {
            hasInitializedSelection = true
            if let preferred = BangumiCollectionType.preferredAvailableType(in: counts) {
                selected = preferred
            }
        }
        do {
            subjects = try await bangumi.context.fetchCollectionSubjects(
                subjectType: subjectType, collectionType: selected, limit: 12, offset: 0)
        } catch {
            loadError = (error as? BangumiError)?.userMessage ?? "\(error)"
            subjects = []
        }
        loaded = true
    }
}

/// 收藏横向条里的单张封面卡。
private struct CollectionTile: View {
    let subject: BangumiSubjectDTO

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            MediaArtwork(
                url: coverURL,
                shape: .poster,
                width: 84,
                cornerRadius: 8,
                // bgm.tv 的封面惯例就是 2:3：给兜底比例，加载前那一帧也严丝合缝。
                nominalRatio: 2.0 / 3.0
            )
            Text(subject.nameCN.isEmpty ? subject.name : subject.nameCN)
                .font(.caption)
                .lineLimit(1)
                .frame(width: 84, alignment: .leading)
        }
    }

    private var coverURL: URL? {
        guard let image = subject.images?.large else { return nil }
        return URL(string: BangumiURL.imageURLString(from: image))
    }
}

extension BangumiCollectionType {
    /// 收藏列表默认优先「在看」，其次「看过」，再兜底任意有数据的类型。
    static func preferredAvailableType(in counts: [BangumiCollectionType: Int]) -> BangumiCollectionType? {
        for type in timelineTypes() where counts[type, default: 0] > 0 {
            return type
        }
        return allTypes().first { counts[$0, default: 0] > 0 }
    }
}
