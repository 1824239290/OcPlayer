#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import OcPlayer

@MainActor
final class ConfigBackupPresentationTests: XCTestCase {
    func testPickerImportsCopyInsteadOfOpeningProviderFileInPlace() async throws {
        try await withImporter { host, _, picker in
            // 配置恢复只读一次，不需要编辑云端原文件。此前直接调用 delegate 的测试
            // 跳过了文件提供器交付阶段，没能发现选择器实际仍处于原地打开模式。
            XCTAssertEqual(picker.documentPickerMode, .import)
            picker.delegate?.documentPickerWasCancelled?(picker)
            try await self.waitUntil("取消后文件选择器未关闭") { host.presentedViewController == nil }
        }
    }

    func testSelectedBackupPresentsRestoreConfirmation() async throws {
        try await checkImportConfirmation(providerDelay: 0)
    }

    func testSlowProviderPresentsConfirmationAfterPickerDismisses() async throws {
        try await checkImportConfirmation(providerDelay: 1)
    }

    func testCancellingPickerDoesNotShowRestoreConfirmation() async throws {
        try await withImporter { host, app, picker in
            let originalKey = app.tmdb.rawAPIKey
            picker.delegate?.documentPickerWasCancelled?(picker)
            try await self.waitUntil("取消后文件选择器未关闭") { host.presentedViewController == nil }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertNil(host.presentedViewController)
            XCTAssertEqual(app.tmdb.rawAPIKey, originalKey)
        }
    }

    private func checkImportConfirmation(providerDelay: TimeInterval) async throws {
        try await withImporter { host, app, picker in
            let originalKey = app.tmdb.rawAPIKey
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("config-presentation-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            let backup = AppConfigBackup(tmdb: TMDbBackupConfig(apiKey: "presentation-test-key"))
            let data = try ConfigBackupCoordinator.encode(backup)
            try data.write(to: url)
            let presenter = BackupFilePresenter(url: url, pendingData: data, saveDelay: providerDelay)
            NSFileCoordinator.addFilePresenter(presenter)
            defer { NSFileCoordinator.removeFilePresenter(presenter) }

            picker.delegate?.documentPicker?(picker, didPickDocumentsAt: [url])
            if providerDelay > 0 {
                try await self.waitUntil("慢速读取不应阻塞选择器关闭或主线程") {
                    self.documentPicker(in: host) == nil
                }
            }
            try await self.waitUntil("选择备份后没有恢复确认框") {
                host.presentedViewController is UIAlertController
            }
            let confirmation = try XCTUnwrap(host.presentedViewController as? UIAlertController)
            XCTAssertTrue(confirmation.actions.contains { $0.title == "覆盖恢复" })
            XCTAssertTrue(confirmation.actions.contains { $0.style == .cancel })
            XCTAssertTrue(confirmation.message?.contains("••••-key") == true)
            XCTAssertFalse(confirmation.message?.contains("presentation-test-key") == true)
            XCTAssertEqual(app.tmdb.rawAPIKey, originalKey, "用户确认前不能覆盖设置")
        }
    }

    private func withImporter(
        _ body: (UIHostingController<AnyView>, AppModel, UIDocumentPickerViewController) async throws -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let app = AppModel()
        let host = UIHostingController(rootView: AnyView(ConfigBackupSection(presentsImporter: true).environment(app)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        host.view.layoutIfNeeded()
        try await waitUntil("文件选择器未呈现") { self.documentPicker(in: host) != nil }
        let picker = try XCTUnwrap(documentPicker(in: host))
        try await Task.sleep(for: .milliseconds(500))
        try await body(host, app, picker)
    }

    private func documentPicker(in controller: UIViewController) -> UIDocumentPickerViewController? {
        if let picker = controller as? UIDocumentPickerViewController { return picker }
        if let presented = controller.presentedViewController, let picker = documentPicker(in: presented) {
            return picker
        }
        for child in controller.children {
            if let picker = documentPicker(in: child) { return picker }
        }
        return nil
    }

    private func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail(message)
        throw NSError(domain: "ConfigBackupPresentationTests", code: 1)
    }
}
#endif
