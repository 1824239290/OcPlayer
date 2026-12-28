# Windows HDR 输出：SDR 显示器不再误开 HDR10

2026-12-26。Windows 端播放《凡人修仙传》最新一集（HEVC Main10、BT.2020/PQ）
出现 HDR 过曝。同一块显示器、同一部片源在 2026-11-15 已验收过 HDR→SDR 映射，
所以这是回归，不是新问题。

## 直接原因

当时应用构建使用上游 liberika v0.3.9（`Config/Kernel.version.json`），其
`crates/erika/src/renderer/d3d11.rs` 这样决定 HDR10：

```rust
if matches!(source.transfer, TransferFunction::Pq)
    && self.try_enable_hdr10_output(source)?
```

而 `try_enable_hdr10_output` 只询问
`IDXGISwapChain3::CheckColorSpaceSupport(DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)`。
这个结果描述的是**交换链**，不是显示器：SDR 桌面上 composition / HWND 交换链都会
返回 `PRESENT = 1`，`SetColorSpace1` 也返回 `S_OK`。本机（S2716Q，2560×1440，
Windows HDR 未启用，`DXGI_OUTPUT_DESC1.ColorSpace = 0`）实测：

```
CreateSwapChainForComposition(r10g10b10a2)=0x00000000
composition: colorSpace=12 check=0x00000000 support=0x1 present=1
composition: SetColorSpace1(HDR10)=0x00000000
```

于是 PQ 码值被写进 HDR10 交换链，再由 DirectComposition 压回 SDR 桌面，高光被裁，
画面即为“过曝”。只要片源是 PQ，且用户没有手动选 SDR 输出，就必然触发。

## 修复（已由内核 fork tag 承载）

2026-12-27 起 `Config/Kernel.version.json` 固定自有 fork `1824239290/Erika` 的
**`v0.3.9+win-hdr.1`**（提交 `e73eaac`，tag 说明：*Windows D3D11 HDR10 display
check fix (PR #315)*）。修复本身在内核里，应用仓库只有钉点变化，
`Scripts/patches/liberika-v0.3.9+win-hdr.1-windows.patch` 不再包含任何 D3D11 改动。

内核实现要点（`crates/erika/src/renderer/d3d11.rs`）：

- `display_output_description`：`MonitorFromWindow` 找到窗口所在显示器，再用
  `IDXGIOutput6::GetDesc1` 读取 `DXGI_OUTPUT_DESC1`。
- `display_hdr10_active`：只有 `AttachedToDesktop` 且
  `ColorSpace == RGB_FULL_G2084_NONE_P2020`（Windows HDR 已开）才允许 HDR10 输出；
  探测失败或窗口不在任何输出上时保持 SDR 路径。
- `hdr10_requested_for_source`：显式 SDR 请求不再被 PQ 源提升为 HDR10。
- 每 500ms 复查一次显示器状态：播放中开关 HDR、拖动窗口换屏、显示器重新接入都会
  自动回到 SDR 色调映射，而不是整个会话沿用第一次的结论。
- `getOutputStatus` 返回真实回退原因：显示器未开 HDR 为 `1`
  （`display_hdr_unsupported`），表面配置失败为 `7`（`surface_configure_failed`）。
- `crates/erika/Cargo.toml` 增加 `Win32_Graphics_Gdi`（`MonitorFromWindow`）。

应用补丁（`liberika-v0.3.9+win-hdr.1-windows.patch`）只保留与 HDR 无关的 Windows
修复：暂停时外挂字幕导入/切换、暂停态 overlay 刷新、同步删除字幕、Windows 解压兼容。

该 tag 基于上游 v0.3.9 之后的 main（26 个提交），除 HDR 外还带入上游的音轨/字幕自动
选择、video cache 复用等更新；HTTP(S) 打开在未显式设置代理时跟随 `HTTP_PROXY` /
`HTTPS_PROXY` / `ALL_PROXY` 环境变量（loopback 主机不走代理）。

## 验证

- 内核侧：`cargo test -p erika hdr10` 已在本机 Release 配置下运行，覆盖显示器判定与
  PQ 提升条件的 12 项全部通过；应用侧 Release 构建 0 错误。
- 播放 HDR 片源时，播放信息面板的“输出”行应为 `SDR · 8bit`，第二行为
  “显示器不支持 HDR”；`hdr10OutputFrames` 应为 0，`sdrTonemapFrames` 随帧增长。
  构建 receipt（`native/OcPlayerCore/x64/build-receipt.json`）的 `kernelTag` 应为
  `v0.3.9+win-hdr.1`、`kernelCommit` 为 `e73eaac1df482a93428200709741235a189d2d4c`。

## 遗留

- HDR 显示器上仍未使用 Windows 的 SDR 白点与面板峰值（上游固定 203 nit 目标、
  PQ 直通）。本次只恢复“SDR 屏不误开 HDR10”；要打磨 HDR 屏表现，再补
  `DisplayConfigGetDeviceInfo` 的 SDR white / 峰值并把它传给 `TargetColorState`。
- 2026-11-15 的 `core/patches/liberika/d9334c6-windows-hdr.patch` 针对旧 Dolby
  分支 d9334c6，只在 `core/Scripts/build-windows-hdr-fixed.ps1` 的独立 demo 里
  生效，与当前 v0.3.9 基线的实现无关，保留作历史参考。
