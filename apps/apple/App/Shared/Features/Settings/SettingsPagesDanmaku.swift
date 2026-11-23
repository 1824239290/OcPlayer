import AppDesignKit
import DanmakuKit
import PlaybackKit
import SwiftUI

/// 设置 → 弹幕：自动加载、弹弹play 网关、anime-skip 跳过片头源与弹幕渲染路线。
struct DanmakuSettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(DanmakuModel.self) private var danmakuModel

    @State private var isEditingGateway = false

    /// 弹幕渲染路线（true = App 层 overlay）。与 `PlaybackPreferences` 同一 key；
    /// 用 @AppStorage 而不是裸 Binding 读，保证 HUD / 别处改值也能刷新。
    @AppStorage(SettingsKeys.danmakuUseOverlayRenderer)
    private var useOverlayRenderer = false
    @AppStorage(SettingsKeys.danmakuOutlineWidth)
    private var danmakuOutlineWidth = 2.0
    @AppStorage(SettingsKeys.danmakuShadowStyle)
    private var danmakuShadowStyle = 3

    private var sanitizedOutlineWidth: Double {
        let clamped = min(max(danmakuOutlineWidth, 0.0), 3.0)
        return clamped.isFinite ? clamped.rounded() : 2.0
    }

    private var sanitizedShadowStyle: Int {
        (0...3).contains(danmakuShadowStyle) ? danmakuShadowStyle : 3
    }

    private var outlineWidthBinding: Binding<Double> {
        Binding(
            get: { sanitizedOutlineWidth },
            set: { newValue in
                danmakuOutlineWidth = newValue
                app.playback?.setDanmakuOutlineWidth(newValue)
            }
        )
    }

    private var shadowStyleBinding: Binding<Int> {
        Binding(
            get: { sanitizedShadowStyle },
            set: { newValue in
                danmakuShadowStyle = newValue
                app.playback?.setDanmakuShadowStyle(newValue)
            }
        )
    }

    /// 内核自己没有弹幕渲染器时不给这个开关：那种情况下 overlay 是唯一选择，
    /// 摆一个假开关比没有更糟。
    private var kernelSupportsDanmaku: Bool {
        PlaybackEngineRegistry.selected?.supportsKernelDanmaku == true
    }

    var body: some View {
        // 2026-10-22（B 方案）：设置页整体脱离 `Form`，改成 `ScrollView` + 玻璃卡片流
        // ——与 MoviePilot 下载页同一套承载；一段 = 一张 `SettingsGlassSection`。
        SettingsGlassPage {
            SettingsGlassSection {
                Toggle("自动加载弹幕", isOn: Binding(
                    get: { danmakuModel.danmaku.isAutoLoadingEnabled },
                    set: { app.setDanmakuAutoLoadingEnabled($0) }
                ))
                .neutralSwitch()
                SettingsGlassDivider()
                // **例外（保留原样）**：网关行是「标题 + 值 + 配置按钮」的组合行，
                // 不是单个 Picker/TextField/Button，原样作为一行放进卡内。
                HStack {
                    Text("网关")
                    Spacer()
                    Text(danmakuModel.dandanplayIsConfigured
                         ? danmakuModel.dandanplayGatewayURLString : "未配置")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("配置") {
                        isEditingGateway = true
                    }
                }
                if !danmakuModel.dandanplayIsConfigured {
                    SettingsNote("未配置网关时不请求网络弹幕，播放不受影响。")
                }
                SettingsGlassDivider()
                SettingsTextRow("anime-skip Client ID（可选）", text: Binding(
                    get: { danmakuModel.animeSkipClientID },
                    set: { danmakuModel.animeSkipClientID = $0 }
                ))
                SettingsNote("填入后启用 anime-skip 跳过片头源（在 anime-skip.com 注册获取）。TheIntroDB 免密钥自动启用。")
            }

            // 渲染路线跟着弹幕偏好走（原先在「设置 → 播放」的「播放内核」卡里）。
            // 内核自带渲染器时才出现，理由见 `kernelSupportsDanmaku`。
            if kernelSupportsDanmaku {
                SettingsGlassSection("弹幕渲染") {
                    Toggle("用内核渲染弹幕", isOn: Binding(
                        get: { !useOverlayRenderer },
                        set: { useOverlayRenderer = !$0 }
                    ))
                    .neutralSwitch()
                    SettingsNote("开 = 内核内置渲染器（与画面同一渲染管线）；关 = App 层渲染（DanmakuRenderKit）。两条路线的画面截图都不含弹幕。改动从下一次播放开始生效。")

                    if !useOverlayRenderer {
                        SettingsGlassDivider()
                        SettingsPickerRow("描边粗细", selection: outlineWidthBinding) {
                            Text("无").tag(0.0)
                            Text("细").tag(1.0)
                            Text("标准").tag(2.0)
                            Text("粗").tag(3.0)
                        }
                        SettingsGlassDivider()
                        SettingsPickerRow("投影样式", selection: shadowStyleBinding) {
                            Text("无").tag(0)
                            Text("柔和").tag(1)
                            Text("中等").tag(2)
                            Text("强烈").tag(3)
                        }
                        SettingsNote("仅在使用内核渲染弹幕时生效。包含自动对比度文字描边与底层投影。")
                    }
                }
            }
        }
        .sheet(isPresented: $isEditingGateway) {
            DanmakuGatewayEntrySheet(
                initialURL: danmakuModel.dandanplayGatewayURLString,
                initialKey: danmakuModel.dandanplayAPIKey
            ) { url, key in
                Task { await app.updateDanmakuGateway(urlString: url, apiKey: key) }
            }
        }
    }
}

/// 弹幕网关地址与 API Key 编辑弹窗。Key 留空表示停用网络弹幕。
struct DanmakuGatewayEntrySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var gatewayURL: String
    @State private var key: String
    let onSubmit: (String, String) -> Void

    init(initialURL: String, initialKey: String, onSubmit: @escaping (String, String) -> Void) {
        _gatewayURL = State(initialValue: initialURL)
        _key = State(initialValue: initialKey)
        self.onSubmit = onSubmit
    }

    var body: some View {
        FormSheetShell(
            title: "弹幕网关",
            symbol: "text.bubble",
            confirmEnabled: gatewayURLIsValid,
            onConfirm: {
                onSubmit(
                    gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    key.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                dismiss()
            },
            confirmLabel: { Text("保存") }
        ) {
            LabeledCredentialField(
                label: "网关地址",
                text: $gatewayURL,
                prompt: "https://gateway.example.com",
                caption: "仅支持 HTTPS 根地址；留空恢复默认网关。",
                kind: .url
            )

            Divider()

            LabeledCredentialField(
                label: "API Key",
                text: $key,
                prompt: "由网关管理员签发",
                caption: "用于获取网络弹幕；留空关闭网络弹幕。",
                kind: .secure
            )
        }
    }

    private var gatewayURLIsValid: Bool {
        let value = gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || DandanplaySettingsStore.normalizedURL(from: value) != nil
    }
}
