import SwiftUI
import UIKit

struct DeviceView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @EnvironmentObject private var wifi: R1WifiServerManager
    @EnvironmentObject private var audio: AudioPlayerManager

    @State private var filePendingDelete: R1RemoteFile?
    @State private var isDownloadingAll = false
    @State private var lastCredentials: R1WifiCredentials?

    private var activeFiles: [R1RemoteFile] {
        wifi.isAuthenticated ? wifi.remoteFiles : ble.remoteFiles
    }

    private var activeDownloadingSid: Int32? {
        wifi.downloadingSessionId ?? ble.downloadingSessionId
    }

    private var activeIsLoadingFiles: Bool {
        wifi.isLoadingFiles || ble.isLoadingFiles
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    statusHeaderSection

                    if let banner = wifi.statusBanner ?? ble.statusBanner {
                        Section {
                            Text(banner)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }

                    wifiHotspotSection

                    if ble.isReady {
                        deviceMetricsSection
                        remoteControlsSection
                    }

                    if ble.isReady || wifi.isAuthenticated {
                        remoteFilesSection
                    } else {
                        scanDiscoverySection
                    }
                }

                if audio.currentPlayingURL != nil {
                    MiniPlayerBar()
                }
            }
            .navigationTitle("恒智易 R1")
            .onChange(of: ble.wifiCredentials) { newValue in
                if let newValue {
                    lastCredentials = newValue
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if ble.isReady {
                        Button("断开蓝牙") {
                            ble.disconnect()
                        }
                        .tint(.red)
                    } else if ble.connectionState.isBusy {
                        Button("停止扫描") {
                            ble.stopScan()
                        }
                    } else {
                        Button("扫描") {
                            ble.startScan()
                        }
                    }
                }
            }
            .alert(
                "确认删除设备上的录音？",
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
                Text("将从 R1 录音卡中永久删除「\(target.displayTitle)」(\(R1Formatters.formatBytes(Int64(target.fileSize))))。如还未保存到手机，请先下载。")
            }
        }
    }

    // MARK: - 顶部连接状态卡

    private var statusHeaderSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: wifi.isAuthenticated ? "wifi.circle.fill" : (ble.isReady ? "checkmark.circle.fill" : (ble.isBluetoothPoweredOn ? "antenna.radiowaves.left.and.right" : "bolt.slash.circle")))
                    .font(.title2)
                    .foregroundStyle(wifi.isAuthenticated || ble.isReady ? Color.green : (ble.isBluetoothPoweredOn ? Color.blue : Color.red))

                VStack(alignment: .leading, spacing: 4) {
                    if wifi.isAuthenticated {
                        Text("\(ble.connectedDeviceName.isEmpty ? "恒智易 R1" : ble.connectedDeviceName) · Wi-Fi 高速就绪")
                            .font(.headline)
                        Text("已连入本地端口 8081（\(wifi.peerDescription)）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(ble.isReady ? (ble.connectedDeviceName.isEmpty ? "恒智易 R1" : ble.connectedDeviceName) : ble.connectionState.label)
                            .font(.headline)
                        Text(ble.bluetoothAuthorizationText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if ble.connectionState.isBusy {
                    ProgressView()
                }
            }
            .padding(.vertical, 4)

            if !ble.isReady {
                HStack(spacing: 12) {
                    Button {
                        ble.connectToSavedOrAutoScan()
                    } label: {
                        Label("快速蓝牙连接", systemImage: "bolt.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isBluetoothPoweredOn || ble.connectionState.isBusy)

                    if ble.hasActiveLink {
                        Button(role: .destructive) {
                            ble.disconnect()
                        } label: {
                            Label("断开", systemImage: "xmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button {
                            ble.startScan()
                        } label: {
                            Label("重新扫描", systemImage: "magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!ble.isBluetoothPoweredOn || ble.connectionState == .scanning)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Wi-Fi 热点高速传输卡

    private var wifiHotspotSection: some View {
        Section {
            if let creds = ble.wifiCredentials ?? lastCredentials {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("热点名称 (SSID)") {
                        Text(creds.ssid)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    LabeledContent("热点密码") {
                        Text(creds.password)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = creds.password
                            wifi.statusBanner = "已复制热点密码：\(creds.password)"
                        } label: {
                            Label("复制密码", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            UIPasteboard.general.string = creds.password
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("打开设置连 Wi-Fi", systemImage: "wifi")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .font(.caption)
                    .padding(.top, 2)
                }
            }

            if ble.isReady && !wifi.isListening {
                Button {
                    Task {
                        if let res = await ble.openWifiHotspot() {
                            lastCredentials = res.credentials
                            UIPasteboard.general.string = res.credentials.password
                        }
                        wifi.startListening(rawToken: ble.rawToken, directToken: ble.useDirectTokenBytes)
                    }
                } label: {
                    Label("开启设备热点并启动高速传输", systemImage: "wifi.router.fill")
                }
            } else if !wifi.isListening {
                Button {
                    wifi.startListening(rawToken: ble.rawToken, directToken: ble.useDirectTokenBytes)
                } label: {
                    Label("启动 8081 接收服务（已手动连热点用）", systemImage: "network")
                }
            } else {
                HStack {
                    if wifi.isAuthenticated {
                        Label("Wi-Fi 已鉴权连接", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else if wifi.isClientConnected {
                        Label("设备已连入，正在握手...", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.orange)
                    } else {
                        Label("8081 监听中，等待设备接入...", systemImage: "dot.radiowaves.left.and.right")
                            .foregroundStyle(.blue)
                    }
                    Spacer()
                    Button(wifi.isAuthenticated ? "关闭热点" : "停止监听", role: .destructive) {
                        Task { await wifi.stopDeviceWifi() }
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }
        } header: {
            Text("Wi-Fi 热点高速传输 (TCP 8081)")
        } footer: {
            Text("蓝牙导出长录音较慢时，先点「开启设备热点并启动高速传输」，再点击「打开设置连 Wi-Fi」连上热点；连上后返回本页面，设备会自动切入 Wi-Fi 高速导出。")
        }
    }

    // MARK: - 扫描候选设备列表

    private var scanDiscoverySection: some View {
        Section {
            if ble.discoveredDevices.isEmpty {
                Text("点击「快速蓝牙连接」或「重新扫描」搜索附近的恒智易 R1（确保卡片未同时连接旧手机或电脑）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ble.discoveredDevices) { dev in
                    Button {
                        ble.connect(peripheralID: dev.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(dev.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                HStack(spacing: 8) {
                                    Text("信号 \(dev.rssi) dBm")
                                    if dev.hasJieliMfg { Text("0xF360") }
                                    if dev.hasService1910 { Text("0x1910") }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        } header: {
            Text("附近设备 (\(ble.discoveredDevices.count))")
        }
    }

    // MARK: - 设备核心参数

    private var deviceMetricsSection: some View {
        Section("设备信息") {
            if let batt = ble.batteryPercent {
                LabeledContent("电池电量") {
                    Label("\(batt)%", systemImage: batt > 20 ? "battery.75" : "battery.25")
                        .foregroundStyle(batt > 20 ? Color.primary : Color.red)
                }
            }

            if let space = ble.storageSpace {
                LabeledContent("存储空间") {
                    Text("\(R1Formatters.formatBytes(space.usedBytes)) / \(R1Formatters.formatBytes(space.totalBytes))")
                        .monospacedDigit()
                }
            }

            if let ssn = ble.ssnInfo {
                LabeledContent("固件版本") {
                    Text("\(ssn.versionFlag)\(ssn.firmwareVersion) · bind=\(ssn.isBind)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                Task {
                    await ble.refreshDeviceStatus()
                    if wifi.isAuthenticated {
                        await wifi.refreshFileList()
                    } else {
                        await ble.refreshFileList()
                    }
                }
            } label: {
                Label("刷新状态与录音列表", systemImage: "arrow.clockwise")
            }
            .disabled(activeDownloadingSid != nil || activeIsLoadingFiles)
        }
    }

    // MARK: - 远程控制与 U 盘模式

    private var remoteControlsSection: some View {
        Section {
            HStack(spacing: 12) {
                if ble.isDeviceRecording {
                    Button(role: .destructive) {
                        Task { await ble.stopRemoteRecording() }
                    } label: {
                        Label("结束录音并刷新", systemImage: "stop.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        Task { await ble.startRemoteRecording() }
                    } label: {
                        Label("开始远程录音", systemImage: "record.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(activeDownloadingSid != nil)
                }
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("U 盘模式（连接电脑拷文件用）")
                    Text(ble.usbStatus?.isEnabled == true ? "当前已开启：设备暂时无法录音" : "日常建议保持关闭")
                        .font(.caption)
                        .foregroundStyle(ble.usbStatus?.isEnabled == true ? .orange : .secondary)
                }
                Spacer()
                Button("开启") {
                    Task { await ble.setUSBMode(true) }
                }
                .buttonStyle(.bordered)
                .disabled(activeDownloadingSid != nil)

                Button("关闭") {
                    Task { await ble.setUSBMode(false) }
                }
                .buttonStyle(.bordered)
                .disabled(activeDownloadingSid != nil)
            }
        } header: {
            Text("远程控制")
        }
    }

    // MARK: - 设备文件列表与下载（Wi-Fi 优先）

    private var remoteFilesSection: some View {
        let files = activeFiles
        let dlSid = activeDownloadingSid
        let rxBytes = wifi.downloadingSessionId != nil ? wifi.downloadBytesReceived : ble.downloadBytesReceived
        let totBytes = wifi.downloadingSessionId != nil ? wifi.downloadBytesTotal : ble.downloadBytesTotal
        let kbps = wifi.downloadingSessionId != nil ? wifi.downloadSpeedKBps : ble.downloadSpeedKBps

        return Section {
            if let sid = dlSid, totBytes > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("\(wifi.downloadingSessionId != nil ? "[Wi-Fi]" : "[BLE]") 正在下载录音 #\(sid)")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button("取消") {
                            if wifi.downloadingSessionId != nil {
                                wifi.cancelDownload()
                            } else {
                                ble.cancelDownload()
                            }
                        }
                        .font(.caption)
                        .tint(.red)
                    }
                    ProgressView(value: Double(rxBytes), total: Double(totBytes))
                    HStack {
                        Text("\(R1Formatters.formatBytes(Int64(rxBytes))) / \(R1Formatters.formatBytes(Int64(totBytes)))")
                        Spacer()
                        Text(String(format: "%.1f KB/s", kbps))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                .padding(.vertical, 4)
            }

            if activeIsLoadingFiles {
                HStack {
                    ProgressView()
                    Text("正在读取录音卡文件列表...")
                        .foregroundStyle(.secondary)
                }
            } else if files.isEmpty {
                Text("录音卡里当前没有录音文件。可以按卡上的实体键录音，或点击上方「开始远程录音」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(files) { file in
                    let localItem = audio.localRecording(for: file)
                    let isThisPlaying = localItem.map { audio.isCurrentItem($0.url) && audio.isPlaying } ?? false

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.displayTitle)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text("\(R1Formatters.formatBytes(Int64(file.fileSize))) · ID \(file.sessionId)")
                                if localItem != nil {
                                    Text("· 已导出")
                                        .foregroundStyle(.green)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        }

                        Spacer(minLength: 4)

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
                            Label(isThisPlaying ? "暂停" : "播放", systemImage: isThisPlaying ? "pause.fill" : "play.fill")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(isThisPlaying ? .orange : .blue)
                        .disabled(localItem == nil && dlSid != nil)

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
                            Label(wifi.isAuthenticated ? "Wi-Fi导出" : "导出", systemImage: "arrow.down.circle")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(dlSid != nil)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            filePendingDelete = file
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .disabled(dlSid != nil)
                    }
                }
            }
        } header: {
            HStack {
                Text("设备上的录音 (\(files.count))\(wifi.isAuthenticated ? " · Wi-Fi 通道" : " · BLE 通道")")
                Spacer()
                if !files.isEmpty {
                    Button(isDownloadingAll ? "下载中..." : "全部导出") {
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
                    }
                    .font(.caption)
                    .disabled(dlSid != nil || isDownloadingAll)
                } else if wifi.isAuthenticated {
                    Button("刷新列表") {
                        Task { await wifi.refreshFileList() }
                    }
                    .font(.caption)
                }
            }
        } footer: {
            Text("左滑条目可删除录音；Wi-Fi 热点接入后列表与导出会自动走 8081 高速通道。")
        }
    }
}
