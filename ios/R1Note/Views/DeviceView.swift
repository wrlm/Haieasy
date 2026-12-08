import SwiftUI

struct DeviceView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @EnvironmentObject private var audio: AudioPlayerManager

    @State private var filePendingDelete: R1RemoteFile?
    @State private var isDownloadingAll = false

    var body: some View {
        NavigationStack {
            List {
                statusHeaderSection

                if let banner = ble.statusBanner {
                    Section {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                if ble.isReady {
                    deviceMetricsSection
                    remoteControlsSection
                    remoteFilesSection
                } else {
                    scanDiscoverySection
                }
            }
            .navigationTitle("恒智易 R1")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if ble.isReady {
                        Button("断开") {
                            ble.disconnect()
                        }
                        .tint(.red)
                    } else if ble.connectionState.isBusy {
                        Button("停止") {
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
                    Task { await ble.deleteRemoteFile(target) }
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
                Image(systemName: ble.isReady ? "checkmark.circle.fill" : (ble.isBluetoothPoweredOn ? "antenna.radiowaves.left.and.right" : "bolt.slash.circle"))
                    .font(.title2)
                    .foregroundStyle(ble.isReady ? .green : (ble.isBluetoothPoweredOn ? .blue : .red))

                VStack(alignment: .leading, spacing: 4) {
                    Text(ble.isReady ? (ble.connectedDeviceName.isEmpty ? "恒智易 R1" : ble.connectedDeviceName) : ble.connectionState.label)
                        .font(.headline)
                    Text(ble.isBluetoothPoweredOn ? ble.bluetoothAuthorizationText : ble.bluetoothAuthorizationText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                        Label("快速连接", systemImage: "bolt.fill")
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

    // MARK: - 扫描候选设备列表

    private var scanDiscoverySection: some View {
        Section {
            if ble.discoveredDevices.isEmpty {
                Text("点击「快速连接」或「重新扫描」搜索附近的恒智易 R1（确保卡片未同时连接旧手机或电脑）。")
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
                    Text("\(R1Formatters.formatBytes(Int64(space.usedBytes))) / \(R1Formatters.formatBytes(Int64(space.totalBytes)))")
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
                    await ble.refreshFileList()
                }
            } label: {
                Label("刷新状态与录音列表", systemImage: "arrow.clockwise")
            }
            .disabled(ble.downloadingSessionId != nil || ble.isLoadingFiles)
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
                    .disabled(ble.downloadingSessionId != nil)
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
                .disabled(ble.downloadingSessionId != nil)

                Button("关闭") {
                    Task { await ble.setUSBMode(false) }
                }
                .buttonStyle(.bordered)
                .disabled(ble.downloadingSessionId != nil)
            }
        } header: {
            Text("远程控制")
        }
    }

    // MARK: - 设备文件列表与 BLE 下载

    private var remoteFilesSection: some View {
        Section {
            if let sid = ble.downloadingSessionId, ble.downloadBytesTotal > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("正在下载录音 #\(sid)")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button("取消") {
                            ble.cancelDownload()
                        }
                        .font(.caption)
                        .tint(.red)
                    }
                    ProgressView(
                        value: Double(ble.downloadBytesReceived),
                        total: Double(ble.downloadBytesTotal)
                    )
                    HStack {
                        Text("\(R1Formatters.formatBytes(Int64(ble.downloadBytesReceived))) / \(R1Formatters.formatBytes(Int64(ble.downloadBytesTotal)))")
                        Spacer()
                        Text(String(format: "%.1f KB/s", ble.downloadSpeedKBps))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                .padding(.vertical, 4)
            }

            if ble.isLoadingFiles {
                HStack {
                    ProgressView()
                    Text("正在读取录音卡文件列表...")
                        .foregroundStyle(.secondary)
                }
            } else if ble.remoteFiles.isEmpty {
                Text("录音卡里当前没有录音文件。可以按卡上的实体键录音，或点击上方「开始远程录音」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ble.remoteFiles) { file in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.displayTitle)
                                .font(.body.weight(.medium))
                            Text("\(R1Formatters.formatBytes(Int64(file.fileSize))) · ID \(file.sessionId)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Spacer()

                        Button {
                            Task {
                                if let saved = await ble.downloadFile(file) {
                                    audio.reloadRecordings()
                                    audio.startPlayback(url: saved)
                                }
                            }
                        } label: {
                            Label("导出播放", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(.bordered)
                        .disabled(ble.downloadingSessionId != nil)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            filePendingDelete = file
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .disabled(ble.downloadingSessionId != nil)
                    }
                }
            }
        } header: {
            HStack {
                Text("设备上的录音 (\(ble.remoteFiles.count))")
                Spacer()
                if !ble.remoteFiles.isEmpty {
                    Button(isDownloadingAll ? "下载中..." : "全部导出") {
                        Task {
                            isDownloadingAll = true
                            defer { isDownloadingAll = false }
                            for f in ble.remoteFiles {
                                if !ble.isReady || ble.lastDownloadCancelled { break }
                                _ = await ble.downloadFile(f)
                            }
                            audio.reloadRecordings()
                        }
                    }
                    .font(.caption)
                    .disabled(ble.downloadingSessionId != nil || isDownloadingAll)
                }
            }
        } footer: {
            Text("左滑条目可从 R1 设备中删除录音；导出的 MP3 录音可在「本地录音」页签直接播放或分享给微信/文件 App。")
        }
    }
}
