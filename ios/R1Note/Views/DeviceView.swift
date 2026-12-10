import SwiftUI
import UIKit

struct DeviceView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @EnvironmentObject private var wifi: R1WifiServerManager
    @EnvironmentObject private var audio: AudioPlayerManager

    @State private var filePendingDelete: R1RemoteFile?
    @State private var isDownloadingAll = false
    @State private var lastCredentials: R1WifiCredentials?
    @State private var showWifiSheet = false
    @State private var copiedPassword = false

    private var activeFiles: [R1RemoteFile] {
        wifi.isAuthenticated ? wifi.remoteFiles : ble.remoteFiles
    }

    private var activeDownloadingSid: Int32? {
        wifi.downloadingSessionId ?? ble.downloadingSessionId
    }

    private var activeIsLoadingFiles: Bool {
        wifi.isLoadingFiles || ble.isLoadingFiles
    }

    private var isConnectedAny: Bool {
        ble.isReady || wifi.isAuthenticated
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 16) {
                        heroDeviceCard

                        if let banner = activeAlertBanner {
                            statusToastBanner(banner)
                        }

                        if let sid = activeDownloadingSid {
                            downloadProgressCard(sessionId: sid)
                        }

                        if isConnectedAny {
                            recordingsSection
                        } else {
                            nearbyDevicesSection
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .background(Color(.systemGroupedBackground))
                .refreshable {
                    if wifi.isAuthenticated {
                        await wifi.refreshFileList()
                    } else if ble.isReady {
                        await ble.refreshDeviceStatus()
                        if !ble.isDeviceRecording {
                            await ble.refreshFileList()
                        }
                    } else {
                        ble.startScan()
                    }
                }

                if audio.currentPlayingURL != nil {
                    MiniPlayerBar()
                }
            }
            .navigationTitle("R1 录音卡")
            .navigationBarTitleDisplayMode(.large)
            .onChange(of: ble.wifiCredentials) { newValue in
                if let newValue {
                    lastCredentials = newValue
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if isConnectedAny {
                        Button {
                            Task {
                                if wifi.isAuthenticated {
                                    await wifi.refreshFileList()
                                } else {
                                    await ble.refreshDeviceStatus()
                                    if !ble.isDeviceRecording {
                                        await ble.refreshFileList()
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(activeDownloadingSid != nil || activeIsLoadingFiles)

                        Menu {
                            Button {
                                showWifiSheet = true
                            } label: {
                                Label(wifi.isListening ? "Wi-Fi 高速通道状态" : "开启 Wi-Fi 高速传输", systemImage: "wifi")
                            }

                            if ble.isReady {
                                Button {
                                    Task { await ble.setUSBMode(!(ble.usbStatus?.isEnabled ?? false)) }
                                } label: {
                                    Label(
                                        ble.usbStatus?.isEnabled == true ? "关闭 U 盘模式" : "开启 U 盘模式",
                                        systemImage: "externaldrive.connected.to.line.below"
                                    )
                                }
                                .disabled(activeDownloadingSid != nil)

                                Divider()

                                Button(role: .destructive) {
                                    ble.disconnect()
                                } label: {
                                    Label("断开蓝牙连接", systemImage: "xmark.circle")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    } else if ble.connectionState.isBusy {
                        Button("停止") {
                            ble.stopScan()
                        }
                    } else {
                        Menu {
                            Button {
                                ble.startScan()
                            } label: {
                                Label("重新扫描附近设备", systemImage: "magnifyingglass")
                            }
                            Button {
                                showWifiSheet = true
                            } label: {
                                Label("仅用 Wi-Fi 接收（已连热点）", systemImage: "wifi")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .sheet(isPresented: $showWifiSheet) {
                wifiTransferSheet
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
            .alert(
                "删除卡内录音？",
                isPresented: Binding(
                    get: { filePendingDelete != nil },
                    set: { if !$0 { filePendingDelete = nil } }
                ),
                presenting: filePendingDelete
            ) { target in
                Button("删除", role: .destructive) {
                    Task {
                        if wifi.isAuthenticated {
                            await wifi.deleteRemoteFile(target)
                        } else {
                            await ble.deleteRemoteFile(target)
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text("将从录音卡永久删除「\(R1DisplayName.shortDate(for: target))」（\(R1Formatters.formatBytes(Int64(target.fileSize)))）。")
            }
        }
    }

    private var activeAlertBanner: String? {
        if ble.usbStatus?.isEnabled == true {
            return "U 盘模式已开启，期间无法录音。请在右上角菜单关闭。"
        }
        if let err = wifi.statusBanner, wifi.isListening && !wifi.isAuthenticated {
            return err
        }
        return nil
    }

    // MARK: - 顶部硬件主卡片

    private var heroDeviceCard: some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                MiniR1CardGraphic(
                    isConnected: isConnectedAny,
                    isWifiActive: wifi.isAuthenticated,
                    isRecording: ble.isDeviceRecording
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text(deviceDisplayName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        Text(statusSummaryText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.12), in: Capsule())

                    if let batt = ble.batteryPercent, ble.isReady {
                        HStack(spacing: 5) {
                            Image(systemName: batteryIconName(for: batt))
                                .foregroundStyle(batt <= 20 ? Color.red : Color.green)
                            Text("\(batt)%")
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        .font(.caption.weight(.medium))
                        .padding(.top, 2)
                    }
                }

                Spacer(minLength: 4)

                if ble.connectionState.isBusy {
                    ProgressView()
                        .tint(.white)
                }
            }

            if let space = ble.storageSpace, ble.isReady {
                VStack(spacing: 6) {
                    HStack {
                        Text("卡内存储")
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer()
                        Text("\(R1Formatters.formatBytes(space.usedBytes)) / \(R1Formatters.formatBytes(space.totalBytes))")
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .font(.caption)

                    GeometryReader { geo in
                        let ratio = space.totalBytes > 0
                            ? min(1.0, max(0.015, Double(space.usedBytes) / Double(space.totalBytes)))
                            : 0.0
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.14))
                            Capsule()
                                .fill(LinearGradient(
                                    colors: [Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.35, green: 0.55, blue: 1.0)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ))
                                .frame(width: max(8, geo.size.width * ratio))
                        }
                    }
                    .frame(height: 5)
                }
            }

            if isConnectedAny {
                HStack(spacing: 10) {
                    if ble.isReady {
                        Button {
                            Task {
                                if ble.isDeviceRecording {
                                    await ble.stopRemoteRecording()
                                } else {
                                    await ble.startRemoteRecording()
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: ble.isDeviceRecording ? "stop.fill" : "record.circle")
                                Text(ble.isDeviceRecording ? "结束录音" : "开始录音")
                            }
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(
                                ble.isDeviceRecording
                                    ? Color.red
                                    : Color(red: 0.96, green: 0.33, blue: 0.32),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .foregroundStyle(.white)
                        }
                        .disabled(activeDownloadingSid != nil)
                    }

                    Button {
                        showWifiSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: wifi.isAuthenticated ? "wifi" : "bolt.horizontal.fill")
                            Text(wifi.isAuthenticated ? "Wi-Fi 高速中" : (wifi.isListening ? "等待热点连入" : "Wi-Fi 极速传"))
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            wifi.isAuthenticated
                                ? Color(red: 0.06, green: 0.68, blue: 0.52)
                                : Color.white.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .foregroundStyle(.white)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        ble.connectToSavedOrAutoScan()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.fill")
                            Text(ble.connectionState.isBusy ? "正在连接..." : "连接录音卡")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.16, green: 0.58, blue: 1.0), Color(red: 0.08, green: 0.45, blue: 0.96)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .foregroundStyle(.white)
                    }
                    .disabled(!ble.isBluetoothPoweredOn || ble.connectionState.isBusy)

                    if ble.hasActiveLink {
                        Button {
                            ble.disconnect()
                        } label: {
                            Text("断开")
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 11)
                                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(.white)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.11, blue: 0.18), Color(red: 0.13, green: 0.17, blue: 0.25)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(.white.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
    }

    private var deviceDisplayName: String {
        if !ble.connectedDeviceName.isEmpty {
            return ble.connectedDeviceName
        }
        if let creds = ble.wifiCredentials ?? lastCredentials, !creds.ssid.isEmpty {
            return creds.ssid
        }
        return "恒智易 R1"
    }

    private var statusDotColor: Color {
        if ble.isDeviceRecording { return .red }
        if wifi.isAuthenticated { return Color(red: 0.2, green: 0.92, blue: 0.72) }
        if ble.isReady { return .green }
        if ble.connectionState.isBusy { return .orange }
        return .gray
    }

    private var statusSummaryText: String {
        if ble.isDeviceRecording { return "正在录音" }
        if wifi.isAuthenticated { return "Wi-Fi 高速通道已就绪" }
        if ble.isReady { return "蓝牙已连接" }
        if !ble.isBluetoothPoweredOn { return ble.bluetoothAuthorizationText }
        return ble.connectionState.label
    }

    private func batteryIconName(for percent: Int) -> String {
        switch percent {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    // MARK: - 轻提示条

    private func statusToastBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 下载进度卡片

    private func downloadProgressCard(sessionId: Int32) -> some View {
        let isWifiDL = wifi.downloadingSessionId != nil
        let rxBytes = isWifiDL ? wifi.downloadBytesReceived : ble.downloadBytesReceived
        let totBytes = isWifiDL ? wifi.downloadBytesTotal : ble.downloadBytesTotal
        let kbps = isWifiDL ? wifi.downloadSpeedKBps : ble.downloadSpeedKBps

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Text(isWifiDL ? "Wi-Fi" : "BLE")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background((isWifiDL ? Color.teal : Color.blue).opacity(0.16), in: Capsule())
                        .foregroundStyle(isWifiDL ? .teal : .blue)
                    Text("正在导出录音")
                        .font(.subheadline.weight(.semibold))
                }
                Spacer()
                Text(String(format: "%.0f KB/s", kbps))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                Button("取消") {
                    if isWifiDL {
                        wifi.cancelDownload()
                    } else {
                        ble.cancelDownload()
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .padding(.leading, 4)
            }

            if totBytes > 0 {
                ProgressView(value: Double(rxBytes), total: Double(totBytes))
                    .tint(isWifiDL ? .teal : .blue)
                HStack {
                    Text("\(R1Formatters.formatBytes(Int64(rxBytes))) / \(R1Formatters.formatBytes(Int64(totBytes)))")
                    Spacer()
                    Text("\(Int(Double(rxBytes) * 100 / Double(totBytes)))%")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 附近设备列表（未连接态）

    private var nearbyDevicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("附近设备")
                    .font(.headline)
                Spacer()
                Button {
                    ble.startScan()
                } label: {
                    Text(ble.connectionState == .scanning ? "扫描中..." : "重新扫描")
                        .font(.subheadline)
                }
                .disabled(!ble.isBluetoothPoweredOn || ble.connectionState == .scanning)
            }
            .padding(.horizontal, 4)

            if ble.discoveredDevices.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "wave.3.right")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("点击上方「连接录音卡」搜索附近的 R1")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(ble.discoveredDevices.enumerated()), id: \.element.id) { index, dev in
                        Button {
                            ble.connect(peripheralID: dev.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "rectangle.portrait.fill")
                                    .font(.title3)
                                    .foregroundStyle(.blue)
                                    .frame(width: 34, height: 34)
                                    .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(signalQualityText(rssi: dev.rssi))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < ble.discoveredDevices.count - 1 {
                            Divider().padding(.leading, 60)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private func signalQualityText(rssi: Int) -> String {
        if rssi >= -60 { return "信号极强" }
        if rssi >= -75 { return "信号良好" }
        return "信号较弱"
    }

    // MARK: - 卡内录音列表

    private var recordingsSection: some View {
        let files = activeFiles
        let dlSid = activeDownloadingSid

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Text("卡内录音")
                        .font(.headline)
                    Text("\(files.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !files.isEmpty {
                    Button {
                        Task {
                            isDownloadingAll = true
                            defer { isDownloadingAll = false }
                            for f in files {
                                if wifi.isAuthenticated {
                                    if wifi.lastDownloadCancelled { break }
                                    _ = await wifi.downloadFile(f)
                                } else {
                                    if !ble.isReady || ble.lastDownloadCancelled { break }
                                    _ = await ble.downloadFile(f)
                                }
                            }
                            audio.reloadRecordings()
                        }
                    } label: {
                        Text(isDownloadingAll ? "导出中..." : "全部导出")
                            .font(.subheadline.weight(.medium))
                    }
                    .disabled(dlSid != nil || isDownloadingAll)
                }
            }
            .padding(.horizontal, 4)

            if ble.isDeviceRecording && !files.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "record.circle.fill")
                        .foregroundStyle(.red)
                    Text("正在录音中，结束录音后将自动刷新最新文件")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            if activeIsLoadingFiles {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取录音列表...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else if files.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: ble.isDeviceRecording ? "record.circle" : "waveform")
                        .font(.title2)
                        .foregroundStyle(ble.isDeviceRecording ? .red : .secondary)
                    Text(ble.isDeviceRecording ? "录音卡正在录制中" : "录音卡内暂无录音")
                        .font(.subheadline.weight(.medium))
                    Text(ble.isDeviceRecording ? "录制期间设备暂不返回文件列表，结束录音后将自动刷新" : "按卡上实体键或点击上方「开始录音」即可录制")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                        remoteFileRow(file, dlSid: dlSid)
                        if index < files.count - 1 {
                            Divider().padding(.leading, 62)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private func remoteFileRow(_ file: R1RemoteFile, dlSid: Int32?) -> some View {
        let localItem = audio.localRecording(for: file)
        let isThisPlaying = localItem.map { audio.isCurrentItem($0.url) && audio.isPlaying } ?? false

        return HStack(spacing: 12) {
            // 独立播放/暂停按钮
            Button {
                if let localItem {
                    audio.togglePlay(localItem)
                } else {
                    Task {
                        let saved = wifi.isAuthenticated
                            ? await wifi.downloadFile(file)
                            : await ble.downloadFile(file)
                        if let saved {
                            audio.reloadRecordings()
                            audio.startPlayback(url: saved)
                        }
                    }
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(isThisPlaying ? Color.orange.opacity(0.16) : Color.blue.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: isThisPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isThisPlaying ? .orange : .blue)
                        .offset(x: isThisPlaying ? 0 : 1)
                }
            }
            .buttonStyle(.plain)
            .disabled(localItem == nil && dlSid != nil)

            VStack(alignment: .leading, spacing: 3) {
                Text(R1DisplayName.shortDate(for: file))
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(R1Formatters.formatBytes(Int64(file.fileSize)))
                        .monospacedDigit()
                    if localItem != nil {
                        Label("已导出", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            // 独立导出按钮
            Button {
                Task {
                    let saved = wifi.isAuthenticated
                        ? await wifi.downloadFile(file)
                        : await ble.downloadFile(file)
                    if saved != nil {
                        audio.reloadRecordings()
                    }
                }
            } label: {
                Text(wifi.isAuthenticated ? "高速导出" : "导出")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        (wifi.isAuthenticated ? Color.teal : Color.blue).opacity(0.12),
                        in: Capsule()
                    )
                    .foregroundStyle(wifi.isAuthenticated ? .teal : .blue)
            }
            .buttonStyle(.plain)
            .disabled(dlSid != nil)

            Menu {
                Button(role: .destructive) {
                    filePendingDelete = file
                } label: {
                    Label("从录音卡删除", systemImage: "trash")
                }
                .disabled(dlSid != nil)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: - Wi-Fi 高速传输弹层（按需展示，不占用主屏）

    private var wifiTransferSheet: some View {
        NavigationStack {
            VStack(spacing: 18) {
                VStack(spacing: 8) {
                    Image(systemName: wifi.isAuthenticated ? "wifi.circle.fill" : "wifi.router.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(wifi.isAuthenticated ? .green : .blue)

                    Text(wifi.isAuthenticated ? "Wi-Fi 高速通道已连接" : (wifi.isClientConnected ? "正在完成握手..." : (wifi.isListening ? "等待连接设备热点" : "Wi-Fi 极速导出")))
                        .font(.title3.weight(.semibold))

                    Text(wifi.isAuthenticated
                         ? "现在返回主页面，所有导出操作将自动走高速 Wi-Fi 通道。"
                         : "开启热点后，下拉控制中心长按 Wi-Fi 连入录音卡热点即可大幅提速。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }
                .padding(.top, 8)

                if let creds = ble.wifiCredentials ?? lastCredentials {
                    VStack(spacing: 10) {
                        HStack {
                            Text("热点名称")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(creds.ssid)
                                .font(.system(.subheadline, design: .monospaced).weight(.medium))
                                .textSelection(.enabled)
                        }
                        Divider()
                        HStack {
                            Text("热点密码")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(creds.password)
                                .font(.system(.subheadline, design: .monospaced).weight(.medium))
                                .textSelection(.enabled)
                            Button(copiedPassword ? "已复制" : "复制") {
                                UIPasteboard.general.string = creds.password
                                copiedPassword = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                                    copiedPassword = false
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.blue.opacity(0.14), in: Capsule())
                        }
                    }
                    .font(.subheadline)
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                VStack(spacing: 10) {
                    if !wifi.isListening {
                        Button {
                            Task {
                                if ble.isReady, let res = await ble.openWifiHotspot() {
                                    lastCredentials = res.credentials
                                    UIPasteboard.general.string = res.credentials.password
                                    copiedPassword = true
                                }
                                wifi.startListening(rawToken: ble.rawToken, directToken: ble.useDirectTokenBytes)
                            }
                        } label: {
                            Text(ble.isReady ? "开启热点并复制密码" : "启动本地 Wi-Fi 接收服务")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.white)
                        }
                    } else if wifi.isAuthenticated {
                        Button {
                            showWifiSheet = false
                        } label: {
                            Text("去导出录音")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.green, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.white)
                        }

                        Button(role: .destructive) {
                            Task {
                                await wifi.stopDeviceWifi()
                                showWifiSheet = false
                            }
                        } label: {
                            Text("关闭热点并恢复蓝牙")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                    } else {
                        Button {
                            if let creds = ble.wifiCredentials ?? lastCredentials {
                                UIPasteboard.general.string = creds.password
                            }
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("前往系统设置连 Wi-Fi")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.white)
                        }

                        Button(role: .destructive) {
                            Task { await wifi.stopDeviceWifi() }
                        } label: {
                            Text("停止等待")
                                .font(.subheadline)
                                .padding(.vertical, 6)
                        }
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showWifiSheet = false }
                }
            }
        }
    }
}

// MARK: - 迷你 R1 硬件图标组件

private struct MiniR1CardGraphic: View {
    let isConnected: Bool
    let isWifiActive: Bool
    let isRecording: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.24), Color(white: 0.13)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.white.opacity(0.22), lineWidth: 0.8)
                )

            VStack(spacing: 8) {
                Circle()
                    .fill(ledColor)
                    .frame(width: 6, height: 6)
                    .shadow(color: ledColor.opacity(0.8), radius: 4)

                HStack(spacing: 2.5) {
                    ForEach([0.45, 0.78, 1.0, 0.72, 0.4], id: \.self) { h in
                        Capsule()
                            .fill(waveColor)
                            .frame(width: 2.5, height: 18 * h)
                    }
                }
            }
        }
        .frame(width: 48, height: 66)
    }

    private var ledColor: Color {
        if isRecording { return Color(red: 1.0, green: 0.35, blue: 0.32) }
        if isWifiActive { return Color(red: 0.2, green: 0.9, blue: 0.75) }
        if isConnected { return Color(red: 0.3, green: 0.85, blue: 0.45) }
        return Color.white.opacity(0.25)
    }

    private var waveColor: Color {
        if isRecording { return Color(red: 1.0, green: 0.45, blue: 0.4) }
        if isWifiActive { return Color(red: 0.22, green: 0.85, blue: 0.98) }
        if isConnected { return Color(red: 0.32, green: 0.72, blue: 1.0) }
        return Color.white.opacity(0.25)
    }
}

// MARK: - 友好标题格式化

enum R1DisplayName {
    private static let sameYearFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM月dd日 HH:mm"
        return f
    }()

    private static let fullDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let timeOnlyFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func shortDate(for file: R1RemoteFile) -> String {
        guard let date = file.recordedDate else {
            return "录音 #\(file.sessionId)"
        }
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "今天 \(timeOnlyFmt.string(from: date))"
        }
        if cal.isDateInYesterday(date) {
            return "昨天 \(timeOnlyFmt.string(from: date))"
        }
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return sameYearFmt.string(from: date)
        }
        return fullDateFmt.string(from: date)
    }

    static func friendlyLocalTitle(from filename: String) -> String {
        let base = (filename as NSString).deletingPathExtension
        // 自动识别默认导出命名：R1_yyyyMMdd_HHmmss_<sid>[_2]
        let parts = base.split(separator: "_")
        if parts.count >= 3, parts[0] == "R1", parts[1].count == 8, parts[2].count == 6 {
            let d = String(parts[1])
            let t = String(parts[2])
            let yyyy = d.prefix(4)
            let mm = d.dropFirst(4).prefix(2)
            let dd = d.dropFirst(6).prefix(2)
            let hh = t.prefix(2)
            let mi = t.dropFirst(2).prefix(2)
            let ss = t.dropFirst(4).prefix(2)
            let suffix = parts.count >= 5 ? " (\(parts[4]))" : ""
            return "\(yyyy)-\(mm)-\(dd) \(hh):\(mi):\(ss)\(suffix)"
        }
        return base
    }
}
