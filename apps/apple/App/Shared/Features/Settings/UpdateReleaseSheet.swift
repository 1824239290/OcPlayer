import SwiftUI

#if os(macOS)
import AppKit
#endif

/// 自动更新提示与关于页共用的版本说明窗口。
struct UpdateReleaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    let release: GitHubRelease
    var onIgnore: (() -> Void)? = nil

    private var checker: AppUpdateChecker { .shared }

    private var releaseTitle: String {
        if let name = release.name, !name.isEmpty { return name }
        return "发现新版本 \(release.tagName)"
    }

    var body: some View {
        VStack(spacing: 0) {
            AppSheetHeader(title: "版本更新", symbol: "sparkles", subtitle: releaseTitle)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 8) {
                        Text("版本 \(release.tagName)")
                        if let date = release.publishedAt {
                            Text("·")
                            Text(date, format: .dateTime.year().month().day())
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    AppSheetDivider()
                    Text("更新日志").font(.callout.weight(.medium))
                    if let body = release.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(verbatim: body)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("作者未提供详细更新日志。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    #if os(macOS)
                    if canInstallInApp, let phase = installPhase {
                        AppSheetDivider()
                        UpdateInstallProgressView(phase: phase)
                    }
                    #endif
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
            }
            AppSheetDivider()
            AppSheetFooter {
                leadingActions
            } actions: {
                primaryActions
            }
        }
        .appSheetSurface()
    }

    // MARK: - Footer actions

    @ViewBuilder
    private var leadingActions: some View {
        #if os(macOS)
        if canInstallInApp && installIsActive {
            Button("稍后") { dismiss() }
                .buttonStyle(AppSheetButtonStyle())
        } else {
            ignoreButton
            if canInstallInApp {
                Button("前往 GitHub") {
                    if release.htmlURL.scheme?.lowercased() == "https" {
                        openURL(release.htmlURL)
                    }
                    dismiss()
                }
                .buttonStyle(AppSheetButtonStyle())
            }
        }
        #else
        ignoreButton
        #endif
    }

    @ViewBuilder
    private var primaryActions: some View {
        #if os(macOS)
        if canInstallInApp {
            if let phase = installPhase {
                switch phase {
                case .downloading:
                    busyButton("正在下载更新…")
                case .verifying:
                    busyButton("正在校验更新…")
                case .extracting:
                    busyButton("正在解压并验证…")
                case .installing:
                    busyButton("正在安装更新…")
                case .ready:
                    Button {
                        restartAndInstall()
                    } label: {
                        Label("重启并更新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(AppSheetButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                case .failed:
                    Button {
                        Task { await checker.downloadUpdate(release) }
                    } label: {
                        Label("重试下载", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(AppSheetButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                case .idle:
                    downloadButton
                }
            } else {
                downloadButton
            }
        } else {
            manualDownloadButton
        }
        #else
        manualDownloadButton
        #endif
    }

    private var ignoreButton: some View {
        Button("忽略此版本") {
            AppUpdateChecker.shared.ignoreVersion(release.tagName)
            onIgnore?()
            dismiss()
        }
        .buttonStyle(AppSheetButtonStyle())
    }

    private var manualDownloadButton: some View {
        Button {
            if release.htmlURL.scheme?.lowercased() == "https" {
                openURL(release.htmlURL)
            }
            dismiss()
        } label: {
            Label("前往下载", systemImage: "arrow.down.circle")
        }
        .buttonStyle(AppSheetButtonStyle(primary: true))
        .keyboardShortcut(.defaultAction)
        .help("前往 GitHub 下载此版本")
    }

    #if os(macOS)
    private var canInstallInApp: Bool { release.macOSUpdateAsset != nil }

    /// 当前展示的弹窗只关心这个版本的下载状态；另一个版本的旧状态不应该出现在这里。
    private var installPhase: AppUpdateInstaller.Phase? {
        let phase = checker.installer.phase
        switch phase {
        case .idle:
            return nil
        case .downloading(let version, _, _),
             .verifying(let version),
             .extracting(let version),
             .ready(let version),
             .installing(let version),
             .failed(let version, _):
            return version == release.tagName ? phase : nil
        }
    }

    private var installIsActive: Bool {
        guard let installPhase else { return false }
        switch installPhase {
        case .downloading, .verifying, .extracting, .installing, .ready:
            return true
        default:
            return false
        }
    }

    private var downloadButton: some View {
        Button {
            Task { await checker.downloadUpdate(release) }
        } label: {
            Label("下载并更新", systemImage: "arrow.down.circle")
        }
        .buttonStyle(AppSheetButtonStyle(primary: true))
        .keyboardShortcut(.defaultAction)
        .help("在 App 内下载并验证这个版本，完成后重启即可更新")
    }

    /// AppKit 在还有 modal sheet 挂着时会直接拒绝 `NSApp.terminate`
    ///（system log: "App termination blocked by modal sheet"）。先关掉本弹窗，
    /// 等它真正撤下，再替换 bundle 并请求退出。
    private func restartAndInstall() {
        dismiss()
        Task { @MainActor in
            for _ in 0..<100 {
                let hasSheet = NSApp.windows.contains {
                    $0.isVisible && ($0.isSheet || $0.sheetParent != nil)
                }
                if !hasSheet { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if NSApp.windows.contains(where: { $0.isVisible && ($0.isSheet || $0.sheetParent != nil) }) {
                // 5 秒后还有别的 sheet 挡着：先不装，保住 .ready，等用户重新点。
                return
            }
            // 也让 SwiftUI 完成 sheet item 绑定的清理，再进入 termination 流程。
            try? await Task.sleep(for: .milliseconds(100))
            AppUpdateChecker.shared.installAndRestartForUpdate()
        }
    }

    private func busyButton(_ title: String) -> some View {
        Button {} label: {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(title)
            }
        }
        .buttonStyle(AppSheetButtonStyle(primary: true))
        .disabled(true)
    }
    #endif
}

#if os(macOS)
/// 弹窗里的下载 / 校验 / 就绪 / 失败状态。
private struct UpdateInstallProgressView: View {
    let phase: AppUpdateInstaller.Phase

    var body: some View {
        switch phase {
        case .downloading(_, let received, let total):
            VStack(alignment: .leading, spacing: 8) {
                if total > 0 {
                    ProgressView(value: Double(min(received, total)), total: Double(total))
                } else {
                    ProgressView()
                }
                HStack(spacing: 8) {
                    Text("正在下载更新…")
                    Spacer(minLength: 8)
                    Text(downloadDetail(received: received, total: total))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        case .verifying:
            Label("正在校验更新包…", systemImage: "checkmark.shield")
                .font(.callout)
        case .extracting:
            Label("正在解压并验证签名…", systemImage: "shippingbox")
                .font(.callout)
        case .ready:
            Label("更新包已下载并验证，重启后完成安装。", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case .installing:
            Label("正在安装更新…", systemImage: "arrow.triangle.2.circlepath")
                .font(.callout)
        case .failed(_, let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .idle:
            EmptyView()
        }
    }

    private func downloadDetail(received: Int64, total: Int64) -> String {
        if total > 0 {
            let percent = Int((Double(received) / Double(total) * 100).rounded())
            return "\(percent)% · \(megabytes(received)) / \(megabytes(total))"
        }
        return megabytes(received)
    }

    private func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
#endif
