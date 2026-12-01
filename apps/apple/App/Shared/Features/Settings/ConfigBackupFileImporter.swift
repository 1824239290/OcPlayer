import SwiftUI
#if os(iOS)
import UIKit
#endif

/// SwiftUI 的 fileImporter 没有关闭动画完成回调。iOS 使用原生文档选择器，
/// 通过 sheet 的 onDismiss 串联恢复确认，避免两个系统弹窗同时呈现。
struct ConfigBackupFileImporter: ViewModifier {
    @Binding var isPresented: Bool
    let onCompletion: (Result<[URL], Error>) -> Void
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(isPresented: $isPresented, onDismiss: onDismiss) {
            ConfigBackupDocumentPicker { urls in
                onCompletion(.success(urls))
                isPresented = false
            } onCancel: {
                isPresented = false
            }
        }
        #else
        content.fileImporter(
            isPresented: $isPresented,
            allowedContentTypes: ConfigBackupDocument.importContentTypes,
            allowsMultipleSelection: false
        ) { result in
            onCompletion(result)
            onDismiss()
        }
        #endif
    }
}

#if os(iOS)
private struct ConfigBackupDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // 配置恢复只读取一次，必须导入应用可读的副本；默认的 asCopy: false
        // 是原地打开云端原文件；此处不需要建立对原文件的持续访问。
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: ConfigBackupDocument.importContentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        AppDiagnostics.logInfo("配置备份：显示文件选择器（复制导入）")
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            AppDiagnostics.logInfo("配置备份：文件选择器已交付副本，数量 \(urls.count)")
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            AppDiagnostics.logInfo("配置备份：取消文件选择")
            onCancel()
        }
    }
}
#endif
