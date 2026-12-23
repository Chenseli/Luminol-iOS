import SwiftUI
import CoreLocation
import UIKit

struct ContentView: View {
    @EnvironmentObject private var manager: BLEGeotagManager

    private var lang: AppLanguage { manager.appLanguage }

    var body: some View {
        TabView {
            SyncTabView()
                .tabItem {
                    Label(lang.t("Sync", "同步"), systemImage: "antenna.radiowaves.left.and.right")
                }

            SettingsTabView()
                .tabItem {
                    Label(lang.t("Settings", "设置"), systemImage: "gearshape")
                }
        }
        .environment(\.locale, lang.locale)
    }
}

// MARK: - Tab 1: Sync

private struct SyncTabView: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @State private var showScanner = false
    @State private var copiedBanner = false
    @State private var copyResetWork: DispatchWorkItem?

    private var lang: AppLanguage { manager.appLanguage }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let logTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        NavigationStack {
            List {
                cameraStatusSection

                if manager.locationAuth != .authorizedAlways {
                    permissionBannerSection
                } else if manager.isReducedAccuracy {
                    preciseLocationBannerSection
                }

                syncSummarySection
                quickActionsSection
                syncPowerSection

                if manager.debugMode {
                    debugDiagnosticsSection
                    debugLogSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Luminol")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showScanner = true
                        manager.startScan()
                    } label: {
                        Label(lang.t("Scan", "扫描"), systemImage: "dot.radiowaves.left.and.right")
                    }
                }
            }
            .sheet(isPresented: $showScanner, onDismiss: {
                manager.stopScan()
            }) {
                CameraScannerSheet(isPresented: $showScanner)
                    .environmentObject(manager)
                    .environment(\.locale, lang.locale)
            }
        }
    }

    // MARK: - Sync Sections

    private var cameraStatusSection: some View {
        Section(lang.t("Camera", "相机")) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.18))
                        .frame(width: 44, height: 44)
                    Image(systemName: statusIcon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(statusColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(manager.savedCameraName ?? "LUMIX DC-S5")
                        .font(.headline)
                    HStack(spacing: 6) {
                        Text(manager.phase.label(in: lang))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if let st = manager.cameraStatus, st.flags.contains(.lowPowerActive) {
                            Text(lang.t("ECO BLE", "省电蓝牙"))
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.2))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                        }
                        if manager.debugMode && manager.isFallbackScanActive {
                            Text("SCAN")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.2))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        }
                    }
                }

                Spacer()

                if manager.savedCameraID == nil {
                    Button(lang.t("Pair", "配对")) {
                        showScanner = true
                        manager.startScan()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 4)

            if manager.savedCameraID != nil && !manager.phase.isConnected {
                Button {
                    manager.reconnectSavedCamera()
                } label: {
                    Label(
                        manager.phase == .waitingForCamera
                            ? lang.t("Reconnect Now", "立即重连")
                            : lang.t("Reconnect Saved Camera", "重连已保存相机"),
                        systemImage: "arrow.clockwise"
                    )
                }
            }
        }
    }

    private var permissionBannerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "location.slash.fill")
                    .foregroundStyle(.orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(lang.t("Enable Always Location", "开启「始终允许」定位权限"))
                        .font(.subheadline.weight(.semibold))
                    Text(lang.t(
                        "Needed for automatic GPS sync when your camera powers on with the phone locked. GPS stays OFF while disconnected.",
                        "用于在锁屏状态下相机开机时自动启动 GPS 同步；相机断开后定位立即关闭，不耗电。"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(
                        manager.needsLocationSettings
                            ? lang.t("Open iOS Settings → Always", "前往系统设置 → 始终")
                            : lang.t("Grant Permission", "授予权限")
                    ) {
                        manager.requestLocationPermission()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var preciseLocationBannerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "scope")
                    .foregroundStyle(.orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(lang.t("Enable Precise Location", "开启「精确位置」"))
                        .font(.subheadline.weight(.semibold))
                    Text(lang.t(
                        "Approximate location (~3 km) is filtered out to protect EXIF accuracy. Turn on Precise Location in iOS Settings.",
                        "关闭精确位置时系统仅提供公里级粗定位，会被自动过滤。请在系统设置中开启「精确位置」。"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(lang.t("Open iOS Settings", "前往系统设置")) {
                        manager.openLocationSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var syncSummarySection: some View {
        Section(lang.t("Sync Status", "同步状态")) {
            LabeledContent(lang.t("Last GPS Sync", "上次定位同步")) {
                if let sent = manager.lastFixSentAt {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(Self.timeFmt.string(from: sent))
                                .font(.system(.subheadline, design: .monospaced))
                            if manager.debugMode {
                                Text("(\(manager.lastFixReason))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(sent, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(lang.t("Never", "未同步"))
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent(lang.t("Last Clock Sync", "上次时间同步")) {
                if let clk = manager.lastClockSentAt {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Self.timeFmt.string(from: clk))
                            .font(.system(.subheadline, design: .monospaced))
                        Text(clk, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(lang.t("Never", "未同步"))
                        .foregroundStyle(.secondary)
                }
            }

            if let loc = manager.lastLocation {
                LabeledContent(lang.t("Location", "当前坐标")) {
                    Text(formatCoordinates(loc.coordinate))
                        .font(.system(.subheadline, design: .monospaced))
                }
                LabeledContent(lang.t("Altitude / Accuracy", "海拔 / 精度")) {
                    let altText = (loc.verticalAccuracy >= 0) ? "\(Int(loc.altitude.rounded())) m" : "-- m"
                    Text("\(altText)  (±\(Int(loc.horizontalAccuracy.rounded())) m)")
                        .font(.system(.subheadline, design: .monospaced))
                }
            } else {
                LabeledContent(
                    lang.t("Location", "当前坐标"),
                    value: manager.phase.isConnected
                        ? lang.t("Acquiring GPS...", "正在获取定位...")
                        : lang.t("Idle (0% drain)", "已待机（零耗电）")
                )
            }

            if let st = manager.cameraStatus {
                LabeledContent(lang.t("Camera EXIF", "相机 EXIF 定位")) {
                    HStack(spacing: 6) {
                        Text(st.flags.contains(.hasFix) ? lang.t("Active", "有效") : lang.t("Empty", "空"))
                            .foregroundStyle(st.flags.contains(.hasFix) ? .green : .secondary)
                        if let age = st.fixAgeSeconds {
                            Text("(\(age)s)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if manager.debugMode {
                LabeledContent(lang.t("Last Status RX", "上次状态回包")) {
                    if let rx = manager.lastStatusRxAt {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(Self.timeFmt.string(from: rx)) · \(manager.lastStatusCmd)")
                                .font(.system(.caption, design: .monospaced))
                            Text(rx, style: .relative)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(lang.t("Never", "无"))
                            .foregroundStyle(.secondary)
                    }
                }

                if let st = manager.cameraStatus {
                    LabeledContent(lang.t("Camera RX Counters", "相机接收计数")) {
                        Text("GPS \(st.gpsRxCount)  ·  CLK \(st.clkSyncCount)")
                            .font(.system(.subheadline, design: .monospaced))
                    }
                    LabeledContent(lang.t("Camera Flags", "相机状态标志")) {
                        Text(formatCameraFlags(st))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LabeledContent(lang.t("Session Sent", "本次发送计数")) {
                        Text("GPS \(manager.totalFixesSent)  ·  CLK \(manager.totalClocksSent)")
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var quickActionsSection: some View {
        Section {
            Button {
                manager.syncNow()
            } label: {
                Label(lang.t("Sync Location & Time Now", "立即同步定位与时间"), systemImage: "paperplane.fill")
            }
            .disabled(!manager.phase.isConnected)

            Button {
                manager.clearCameraFix()
            } label: {
                Label(lang.t("Clear Camera Location", "清除相机当前定位"), systemImage: "xmark.circle")
            }
            .disabled(!manager.phase.isConnected)
        }
    }

    private var syncPowerSection: some View {
        Section {
            Picker(lang.t("Power Profile", "功耗模式"), selection: $manager.powerMode) {
                ForEach(SyncPowerMode.allCases) { mode in
                    Text(mode.title(in: lang)).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(manager.powerMode.subtitle(in: lang))
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(lang.t("Auto Clock & Timezone Sync", "自动同步时间与时区"), isOn: $manager.autoClockSync)
            Toggle(lang.t("Background Auto-Reconnect", "后台自动重连"), isOn: $manager.autoReconnect)
        } header: {
            Text(lang.t("Sync & Power", "同步与功耗"))
        } footer: {
            Text(lang.t(
                "Keep Luminol suspended in the background (do not force-swipe it away) so iOS automatically reconnects when your DC-S5 powers on.",
                "请保持 Luminol 在后台挂起（不要在多任务中手动上划杀掉），相机开机后 iOS 会自动唤醒并重连。"
            ))
        }
    }

    // MARK: - Debug Mode Sections

    private var debugDiagnosticsSection: some View {
        Section(lang.t("Debug Diagnostics", "调试诊断")) {
            LabeledContent(lang.t("BLE / CBState", "蓝牙 / 外设状态")) {
                Text("\(BLEGeotagManager.btStateLabel(manager.bluetoothState)) · \(manager.peripheralStateLabel)")
                    .font(.system(.caption, design: .monospaced))
            }
            LabeledContent(lang.t("GATT / Notify / MTU", "GATT / 订阅 / MTU")) {
                Text("\(manager.gattCharsReady) · Sub=\(manager.isNotifySubscribed ? "Y" : "N") · \(manager.maxWriteNoRespLen)B")
                    .font(.system(.caption, design: .monospaced))
            }
            LabeledContent(lang.t("RSSI / Reconn / BG", "信号 / 重连 / 后台唤醒")) {
                let rssiStr = manager.lastRSSI.map { "\($0)dBm" } ?? "--"
                Text("\(rssiStr) · #\(manager.reconnectCount) · BG:\(manager.restoreCount)")
                    .font(.system(.caption, design: .monospaced))
            }
            if let connAt = manager.connectedAt, manager.phase.isConnected {
                LabeledContent(lang.t("Connected Since", "本次建连时间")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Self.timeFmt.string(from: connAt))
                            .font(.system(.caption, design: .monospaced))
                        Text(connAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let discAt = manager.disconnectedAt {
                LabeledContent(lang.t("Last Disconnect", "上次断连")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(Self.timeFmt.string(from: discAt))
                            .font(.system(.caption, design: .monospaced))
                        Text(manager.lastDisconnectReason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            LabeledContent(lang.t("GPS Engine / Auth", "定位引擎 / 权限")) {
                Text("\(manager.gpsRunning ? "ON" : "OFF") · \(LocationSyncService.authLabel(manager.locationAuth, in: lang))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(manager.gpsRunning ? .green : .secondary)
            }
            LabeledContent(lang.t("Raw GPS / Dropped", "原始定位 / 过滤数")) {
                let accStr = manager.lastRawAccuracy.map { "±\(Int($0.rounded()))m" } ?? "--"
                let tStr = manager.lastRawAt.map { Self.timeFmt.string(from: $0) } ?? "--"
                Text("\(accStr) @\(tStr) · drop=\(manager.gpsFilteredCount)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if let id = manager.savedCameraID {
                LabeledContent(lang.t("Saved UUID", "已保存 UUID")) {
                    Text(String(id.uuidString.prefix(18)) + "...")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var debugLogSection: some View {
        Section {
            HStack {
                Button {
                    UIPasteboard.general.string = manager.exportLogsText()
                    copiedBanner = true
                    copyResetWork?.cancel()
                    let work = DispatchWorkItem { copiedBanner = false }
                    copyResetWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
                } label: {
                    Label(
                        copiedBanner ? lang.t("Copied!", "已复制！") : lang.t("Copy Debug Dump", "复制完整调试日志"),
                        systemImage: copiedBanner ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(role: .destructive) {
                    manager.clearLogs()
                } label: {
                    Text(lang.t("Clear", "清空"))
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(manager.logs.isEmpty)
            }

            if manager.logs.isEmpty {
                Text(lang.t("No events yet", "暂无日志"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(manager.logs.prefix(60)) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(Self.logTimeFmt.string(from: entry.timestamp))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(entry.message)
                            .font(.system(.caption2, design: .monospaced))
                    }
                }
            }
        } header: {
            Text(lang.t("Activity Log (\(manager.logs.count))", "活动日志 (\(manager.logs.count))"))
        }
    }

    // MARK: - Helpers

    private var statusColor: Color {
        switch manager.phase {
        case .connected:            return .green
        case .waitingForCamera, .connecting, .discovering, .scanning:
            return .orange
        case .unpaired, .disconnected:
            return .gray
        case .bluetoothUnavailable: return .red
        }
    }

    private var statusIcon: String {
        switch manager.phase {
        case .connected:            return "camera.aperture"
        case .waitingForCamera:     return "antenna.radiowaves.left.and.right"
        case .connecting, .discovering, .scanning:
            return "dot.radiowaves.left.and.right"
        case .unpaired, .disconnected:
            return "camera"
        case .bluetoothUnavailable: return "exclamationmark.triangle.fill"
        }
    }

    private func formatCoordinates(_ c: CLLocationCoordinate2D) -> String {
        let latH = c.latitude >= 0 ? "N" : "S"
        let lonH = c.longitude >= 0 ? "E" : "W"
        return String(format: "%.5f°%@ %.5f°%@", abs(c.latitude), latH, abs(c.longitude), lonH)
    }

    private func formatCameraFlags(_ st: GeotagProtocol.CameraStatus) -> String {
        var parts: [String] = ["v\(st.protoVersion)"]
        if st.flags.contains(.geotagEnabled)  { parts.append("EN") }
        if st.flags.contains(.hasFix)         { parts.append("FIX") }
        if st.flags.contains(.clockSyncOn)    { parts.append("CLK") }
        if st.flags.contains(.lowPowerActive) { parts.append("LP") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Tab 2: Settings

private struct SettingsTabView: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @State private var showForgetConfirm = false
    @State private var copiedBanner = false
    @State private var copyResetWork: DispatchWorkItem?

    private var lang: AppLanguage { manager.appLanguage }

    var body: some View {
        NavigationStack {
            List {
                cameraPermissionsSection
                appearanceLanguageSection
                developerSection
                aboutSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle(lang.t("Settings", "设置"))
            .confirmationDialog(
                lang.t("Forget saved camera?", "忘记已保存的相机？"),
                isPresented: $showForgetConfirm,
                titleVisibility: .visible
            ) {
                Button(lang.t("Forget Camera", "忘记相机"), role: .destructive) {
                    manager.forgetCamera()
                }
                Button(lang.t("Cancel", "取消"), role: .cancel) {}
            } message: {
                Text(lang.t(
                    "Background auto-reconnect will stop until you pair again.",
                    "忘记后将停止后台自动重连，下次需要重新扫描配对。"
                ))
            }
        }
    }

    private var cameraPermissionsSection: some View {
        Section(lang.t("Camera & Permissions", "相机与权限")) {
            LabeledContent(lang.t("Saved Camera", "已保存相机")) {
                Text(manager.savedCameraName ?? lang.t("None", "无"))
                    .foregroundStyle(.secondary)
            }

            LabeledContent(lang.t("Location Permission", "定位权限")) {
                HStack(spacing: 8) {
                    Text(LocationSyncService.authLabel(manager.locationAuth, in: lang))
                        .foregroundStyle(manager.locationAuth == .authorizedAlways ? .green : .orange)
                    if manager.locationAuth != .authorizedAlways {
                        Button(
                            manager.needsLocationSettings
                                ? lang.t("Settings", "去设置")
                                : lang.t("Grant", "授权")
                        ) {
                            manager.requestLocationPermission()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            if manager.savedCameraID != nil {
                Button(role: .destructive) {
                    showForgetConfirm = true
                } label: {
                    Label(lang.t("Forget Saved Camera", "忘记已保存相机"), systemImage: "trash")
                }
            }
        }
    }

    private var appearanceLanguageSection: some View {
        Section(lang.t("Language", "语言")) {
            Picker(lang.t("App Language", "界面语言"), selection: $manager.appLanguage) {
                ForEach(AppLanguage.allCases) { opt in
                    Text(opt.optionTitle(in: lang)).tag(opt)
                }
            }
        }
    }

    private var developerSection: some View {
        Section {
            Toggle(lang.t("Debug Mode", "调试模式"), isOn: $manager.debugMode)

            if manager.debugMode {
                Button {
                    UIPasteboard.general.string = manager.exportLogsText()
                    copiedBanner = true
                    copyResetWork?.cancel()
                    let work = DispatchWorkItem { copiedBanner = false }
                    copyResetWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
                } label: {
                    Label(
                        copiedBanner ? lang.t("Copied Debug Dump!", "已复制调试日志！") : lang.t("Copy Debug Dump", "复制完整调试日志"),
                        systemImage: copiedBanner ? "checkmark" : "doc.on.doc"
                    )
                }
            }
        } header: {
            Text(lang.t("Developer", "开发者"))
        } footer: {
            Text(lang.t(
                "When enabled, the Sync tab displays detailed BLE/GATT/GPS diagnostics, camera flags, and millisecond activity logs.",
                "开启后，「同步」页将显示 BLE/GATT/GPS 底层诊断、相机状态标志与毫秒级活动日志。"
            ))
        }
    }

    private var aboutSection: some View {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return Section(lang.t("About", "关于")) {
            LabeledContent(lang.t("Version", "版本"), value: appVer)
            LabeledContent(lang.t("Protocol", "协议"), value: "BLE GATT v1 · DC-S5")
        }
    }
}

// MARK: - Camera Scanner Sheet

private struct CameraScannerSheet: View {
    @EnvironmentObject private var manager: BLEGeotagManager
    @Binding var isPresented: Bool

    private var lang: AppLanguage { manager.appLanguage }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if manager.bluetoothState != .poweredOn {
                        HStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(manager.phase.label(in: lang))
                                    .font(.subheadline.weight(.medium))
                                Text(lang.t(
                                    "Turn on Bluetooth and grant Bluetooth permission in iOS Settings.",
                                    "请打开蓝牙并在系统设置中授予蓝牙权限。"
                                ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    } else if manager.discoveredCameras.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(lang.t("Searching for Luminol-S5...", "正在搜索 Luminol-S5..."))
                                    .font(.subheadline)
                                Text(lang.t(
                                    "Enable Luminol → GPS Sync on your DC-S5.",
                                    "请在 DC-S5 的 Luminol 菜单中开启「GPS同步」。"
                                ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(manager.discoveredCameras) { cam in
                            Button {
                                manager.selectAndConnect(cameraID: cam.id)
                                isPresented = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cam.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                        Text(cam.id.uuidString.prefix(13) + "...")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(cam.rssi) dBm")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text(lang.t("Nearby Cameras", "附近的相机"))
                }
            }
            .navigationTitle(lang.t("Pair Camera", "配对相机"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(lang.t("Close", "关闭")) {
                        isPresented = false
                    }
                }
            }
        }
    }
}
