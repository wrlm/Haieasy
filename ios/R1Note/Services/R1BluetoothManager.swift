import Combine
import CoreBluetooth
import Foundation

struct DiscoveredR1Device: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let hasService1910: Bool
    let hasJieliMfg: Bool
    let mfgHex: String
}

struct R1LogEntry: Identifiable {
    enum Level {
        case info, success, warning, error
    }
    let id = UUID()
    let time: String
    let level: Level
    let message: String
}

enum R1ConnectionState: Equatable {
    case idle
    case scanning
    case connecting
    case handshaking
    case ready
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未连接"
        case .scanning: return "正在扫描周边 R1 设备..."
        case .connecting: return "正在建立蓝牙连接..."
        case .handshaking: return "正在对暗号握手..."
        case .ready: return "已就绪"
        case .failed(let msg): return "连接失败：\(msg)"
        }
    }

    var isBusy: Bool {
        switch self {
        case .scanning, .connecting, .handshaking: return true
        default: return false
        }
    }
}

@MainActor
final class R1BluetoothManager: NSObject, ObservableObject {
    // MARK: - 持久化配置
    /// 首次打开自动生成本机专属随机 Token；已连过卡的老用户升级时保留原默认 Token 避免断连
    private static func loadOrInitializeRawToken() -> String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "r1_raw_token"),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return saved
        }
        let hasExistingDevice = !(defaults.string(forKey: "r1_saved_peripheral_id") ?? "").isEmpty
        let initial = hasExistingDevice ? R1Constants.defaultRawToken : R1Protocol.generateRandomToken()
        defaults.set(initial, forKey: "r1_raw_token")
        return initial
    }

    @Published var rawToken: String = R1BluetoothManager.loadOrInitializeRawToken() {
        didSet { UserDefaults.standard.set(rawToken, forKey: "r1_raw_token") }
    }
    @Published var useDirectTokenBytes: Bool = UserDefaults.standard.bool(forKey: "r1_use_direct_token") {
        didSet { UserDefaults.standard.set(useDirectTokenBytes, forKey: "r1_use_direct_token") }
    }
    @Published var savedPeripheralID: String = UserDefaults.standard.string(forKey: "r1_saved_peripheral_id") ?? "" {
        didSet { UserDefaults.standard.set(savedPeripheralID, forKey: "r1_saved_peripheral_id") }
    }
    @Published var scanAllDevices: Bool = UserDefaults.standard.bool(forKey: "r1_scan_all_devices") {
        didSet { UserDefaults.standard.set(scanAllDevices, forKey: "r1_scan_all_devices") }
    }

    // MARK: - UI 状态
    @Published var bluetoothAuthorizationText: String = "蓝牙初始化中..."
    @Published var isBluetoothPoweredOn: Bool = false
    @Published var connectionState: R1ConnectionState = .idle
    @Published var discoveredDevices: [DiscoveredR1Device] = []

    @Published var connectedDeviceName: String = ""
    @Published var maxWriteLength: Int = 0
    @Published var ssnInfo: R1SSNInfo?
    @Published var handshakeResult: R1HandshakeResult?
    @Published var batteryPercent: Int?
    @Published var storageSpace: R1StorageSpace?
    @Published var usbStatus: R1USBStatus?
    @Published var wifiCredentials: R1WifiCredentials?
    @Published var isDeviceRecording: Bool = false
    @Published var statusConfirmed: Bool = false

    @Published var remoteFiles: [R1RemoteFile] = []
    @Published var isLoadingFiles: Bool = false

    @Published var downloadingSessionId: Int32?
    @Published var downloadBytesReceived: Int = 0
    @Published var downloadBytesTotal: Int = 0
    @Published var downloadSpeedKBps: Double = 0
    @Published var lastDownloadCancelled: Bool = false
    @Published var statusBanner: String?

    @Published var logs: [R1LogEntry] = []

    // MARK: - 回调衔接
    var onFileSaved: ((URL) -> Void)?

    // MARK: - CoreBluetooth 内部对象
    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var connectedPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    // 同步等待器
    private var pendingNotifyReadyContinuation: CheckedContinuation<Void, Error>?
    private struct CommandWaiter {
        let id: UUID
        let cmdId: UInt16?
        let continuation: CheckedContinuation<[(UInt16, Data)], Never>
    }
    private var pendingCommandWaiters: [CommandWaiter] = []
    private var commandBuffer: [(UInt16, Data)] = []

    // 当前下载会话缓冲（使用引用类型避免大文件写包触发 Copy-on-Write 拷贝）
    private final class ActiveDownload {
        let sessionId: Int32
        let totalSize: Int
        var buffer: [UInt8]
        var covered: [Bool]
        var receivedUniqueCount: Int
        var lastPacketTime: Date

        init(sessionId: Int32, totalSize: Int) {
            self.sessionId = sessionId
            self.totalSize = totalSize
            self.buffer = [UInt8](repeating: 0, count: totalSize)
            self.covered = [Bool](repeating: false, count: totalSize)
            self.receivedUniqueCount = 0
            self.lastPacketTime = Date()
        }
    }
    private var activeDownload: ActiveDownload?
    private var downloadCancelled = false
    private var activeTask: Task<Void, Never>?

    private let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - 日志

    func log(_ message: String, level: R1LogEntry.Level = .info) {
        let entry = R1LogEntry(time: logTimeFormatter.string(from: Date()), level: level, message: message)
        logs.append(entry)
        if logs.count > 300 {
            logs.removeFirst(logs.count - 300)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - 扫描与连接控制

    func startScan() {
        guard isBluetoothPoweredOn else {
            statusBanner = "请先在系统设置中打开蓝牙并授予权限"
            return
        }
        activeTask?.cancel()
        discoveredDevices.removeAll()
        peripheralsByID.removeAll()
        connectionState = .scanning
        statusBanner = nil
        log("开始扫描低功耗蓝牙设备（\(scanAllDevices ? "显示全部设备" : "仅匹配 R1 / 0x1910 / 0xF360")）...")

        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        activeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if case .scanning = self.connectionState {
                self.centralManager.stopScan()
                self.connectionState = .idle
                self.log("扫描结束，共发现 \(self.discoveredDevices.count) 台候选设备")
                if self.discoveredDevices.isEmpty {
                    self.statusBanner = "未扫描到 R1 录音卡：请确认卡片已开机且未连接其他手机"
                }
            }
        }
    }

    func stopScan() {
        activeTask?.cancel()
        centralManager.stopScan()
        if case .scanning = connectionState {
            connectionState = .idle
        }
    }

    func connectToSavedOrAutoScan() {
        if let savedUUID = UUID(uuidString: savedPeripheralID),
           let known = centralManager.retrievePeripherals(withIdentifiers: [savedUUID]).first {
            peripheralsByID[known.identifier] = known
            log("命中历史配对设备缓存：\(known.name ?? known.identifier.uuidString)")
            connect(peripheralID: known.identifier)
            return
        }
        startScan()
    }

    func connect(peripheralID: UUID) {
        guard let peripheral = peripheralsByID[peripheralID] else {
            statusBanner = "设备句柄失效，请重新扫描"
            return
        }
        activeTask?.cancel()
        centralManager.stopScan()

        resetSessionData(keepDiscovery: true)
        connectionState = .connecting
        connectedPeripheral = peripheral
        connectedDeviceName = peripheral.name ?? "恒智易 R1"
        statusBanner = nil
        log("正在连接 \(connectedDeviceName) (\(peripheralID.uuidString.prefix(8)))...")
        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        activeTask?.cancel()
        downloadCancelled = true
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        resetSessionData(keepDiscovery: true)
        connectionState = .idle
        log("已主动断开连接")
    }

    // MARK: - 握手与初始化序列

    private func runPostDiscoveryHandshake() async {
        connectionState = .handshaking
        do {
            // 1. 等待 Notify 订阅生效
            try await enableNotificationsAndWait()

            // 2. 第一段握手：读取 SSN（无需 token）
            log("-> 发送 HANDSHAKE step1 (读 SSN): 01 01 00 02 01 00")
            let step1Frames = try await sendAndCollect(
                R1Protocol.buildHandshakeStep1(),
                waitForCmd: R1Constants.CommandID.ssn.rawValue,
                timeout: 4.0
            )
            guard let ssnPayload = step1Frames.first(where: { $0.0 == R1Constants.CommandID.ssn.rawValue })?.1,
                  let ssn = R1Protocol.parseSSN(ssnPayload) else {
                throw NSError(domain: "R1", code: 1, userInfo: [NSLocalizedDescriptionKey: "未收到 SSN 回包"])
            }
            ssnInfo = ssn
            if !ssn.deviceName.isEmpty {
                connectedDeviceName = ssn.deviceName
            }
            wifiCredentials = R1Protocol.deriveWifiCredentials(ssn: ssn, deviceName: ssn.deviceName, bleName: connectedDeviceName)
            let pc = R1Protocol.calcProductCode(deviceName: ssn.deviceName)
            log("<- SSN: deviceName=\(ssn.deviceName), fw=\(ssn.versionFlag)\(ssn.firmwareVersion), isBind=\(ssn.isBind), productCode=\(pc)", level: .success)

            // 3. 第二段握手：Token 鉴权
            let hs2 = R1Protocol.buildHandshakeStep2(
                rawToken: rawToken,
                deviceName: ssn.deviceName,
                useDirectTokenBytes: useDirectTokenBytes
            )
            log("-> 发送 HANDSHAKE step2 (Token 鉴权, \(hs2.count)B)")
            let step2Frames = try await sendAndCollect(
                hs2,
                waitForCmd: R1Constants.CommandID.handshake.rawValue,
                timeout: 4.0
            )
            guard let hsPayload = step2Frames.first(where: { $0.0 == R1Constants.CommandID.handshake.rawValue })?.1,
                  let hs = R1Protocol.parseHandshake(hsPayload) else {
                throw NSError(domain: "R1", code: 2, userInfo: [NSLocalizedDescriptionKey: "未收到握手鉴权回包"])
            }
            handshakeResult = hs
            guard hs.isSuccess else {
                let errMsg = "握手被拒 (status=\(hs.status))：设备绑定了其他 Token。请到「设置」填写原 Token，或确认不需要旧绑定时使用手动解绑。"
                log(errMsg, level: .error)
                connectionState = .failed("鉴权失败 status=\(hs.status)")
                statusBanner = errMsg
                return
            }

            savedPeripheralID = connectedPeripheral?.identifier.uuidString ?? savedPeripheralID
            connectionState = .ready
            log("<- 握手成功！(status=0, tz=\(hs.timezone))", level: .success)

            // 4. 给固件短暂喘息后先查 STATUS（不主动在录制中途改写硬件时钟 TIME）
            try? await Task.sleep(nanoseconds: 200_000_000)
            await refreshDeviceStatus()
            if statusConfirmed && !isDeviceRecording {
                await syncTime()
                await refreshFileList()
            } else if isDeviceRecording {
                log("检测到录音卡正在录制中，跳过校时与列表拉取（停止录音后将自动刷新）", level: .info)
            } else {
                log("⚠️ 未收到设备状态回包，跳过列表拉取以免误判；请点右上角刷新重试", level: .warning)
                statusBanner = "握手成功但暂未收到设备状态回包（若正在长时间录音或刚重连，请点右上角刷新重试）"
            }
        } catch {
            log("握手失败：\(error.localizedDescription)", level: .error)
            connectionState = .failed(error.localizedDescription)
            statusBanner = error.localizedDescription
        }
    }

    // MARK: - 业务操作

    func syncTime() async {
        guard isReady else { return }
        let now = Date()
        let pkt = R1Protocol.buildTimeSync(date: now)
        let txHex = pkt.map { String(format: "%02x", $0) }.joined(separator: " ")
        let frames = (try? await sendAndCollect(pkt, waitForCmd: R1Constants.CommandID.time.rawValue, timeout: 2.0)) ?? []
        if let payload = frames.first(where: { $0.0 == R1Constants.CommandID.time.rawValue })?.1 {
            let rxHex = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
            log("<- TIME (cmd=4) 校时回包 len=\(payload.count) rx=[\(rxHex)] (tx=[\(txHex)])", level: .success)
        } else {
            log("⚠️ TIME (cmd=4) 校时未收到回包 (tx=[\(txHex)])", level: .warning)
        }
    }

    func refreshDeviceStatus() async {
        guard isReady else { return }
        var gotStatus = false
        for attempt in 1...3 {
            guard isReady else { return }
            if attempt == 2 {
                _ = try? await sendAndCollect(R1Protocol.buildHeartbeat(), waitForCmd: R1Constants.CommandID.heartbeat.rawValue, timeout: 0.8)
            }
            if let statusFrames = try? await sendAndCollect(R1Protocol.buildStatusQuery(), waitForCmd: R1Constants.CommandID.status.rawValue, timeout: 2.2),
               let payload = statusFrames.first(where: { $0.0 == R1Constants.CommandID.status.rawValue })?.1,
               let devStatus = R1Protocol.parseDeviceStatus(payload) {
                gotStatus = true
                isDeviceRecording = devStatus.isRecording
                statusConfirmed = true
                if statusBanner?.contains("暂未收到设备状态") == true {
                    statusBanner = nil
                }
                let hex = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
                log("<- STATUS (cmd=3) state=0x\(String(format: "%02x", devStatus.stateCode)) recording=\(devStatus.isRecording) hex=[\(hex)]")
                break
            }
            if attempt < 3 {
                log("⚠️ STATUS (cmd=3) 第 \(attempt) 次未收到回包，正在重试...", level: .warning)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        if !gotStatus {
            statusConfirmed = false
            log("⚠️ STATUS (cmd=3) 连续 3 次未收到回包（设备可能处于长时间录音或蓝牙繁忙）", level: .warning)
        }

        for attempt in 1...2 {
            guard isReady else { return }
            if let battFrames = try? await sendAndCollect(R1Protocol.buildBatteryQuery(), waitForCmd: R1Constants.CommandID.battery.rawValue, timeout: 2.0),
               let payload = battFrames.first(where: { $0.0 == R1Constants.CommandID.battery.rawValue })?.1,
               let batt = R1Protocol.parseBattery(payload) {
                batteryPercent = batt
                break
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }

        if statusConfirmed && !isDeviceRecording,
           let spaceFrames = try? await sendAndCollect(R1Protocol.buildSystemSpaceQuery(), waitForCmd: R1Constants.CommandID.systemSpace.rawValue, timeout: 2.5),
           let payload = spaceFrames.first(where: { $0.0 == R1Constants.CommandID.systemSpace.rawValue })?.1,
           let space = R1Protocol.parseSystemSpace(payload) {
            storageSpace = space
        }

        let stateLabel: String
        if isDeviceRecording {
            stateLabel = "录音中"
        } else if statusConfirmed {
            stateLabel = "空闲"
        } else {
            stateLabel = "状态未知（未收到 STATUS 回包）"
        }
        let battStr = batteryPercent.map { "\($0)%" } ?? "未知"
        let spaceStr = storageSpace.map {
            "\(R1Formatters.formatBytes($0.usedBytes)) / \(R1Formatters.formatBytes($0.totalBytes))"
        } ?? (isDeviceRecording ? "录制中暂不可读" : "未知")
        log("设备状态：\(stateLabel)，电量 \(battStr)，存储 \(spaceStr)")
    }

    func refreshFileList() async {
        guard isReady else { return }
        isLoadingFiles = true
        defer { isLoadingFiles = false }

        var bySessionID: [Int32: R1RemoteFile] = [:]
        var nextStart: Int32 = 0
        var expectedTotal: Int? = nil

        var receivedAnyListPage = false
        var receivedRawListFrame = false
        for _ in 0..<16 {
            let pkt = R1Protocol.buildSessionList(start: nextStart, single: 0)
            let frames = (try? await sendAndCollect(pkt, waitForCmd: R1Constants.CommandID.sessionList.rawValue, timeout: 3.0)) ?? []
            let listFrames = frames.filter { $0.0 == R1Constants.CommandID.sessionList.rawValue }
            if !listFrames.isEmpty {
                receivedRawListFrame = true
            }
            let pages = listFrames.compactMap { R1Protocol.parseSessionList($0.1) }

            if pages.isEmpty { break }
            receivedAnyListPage = true

            var addedThisRound = 0
            for page in pages {
                expectedTotal = Int(page.totals)
                for item in page.items {
                    if bySessionID[item.sessionId] == nil {
                        addedThisRound += 1
                    }
                    bySessionID[item.sessionId] = item
                }
            }

            if let total = expectedTotal {
                if bySessionID.count >= total || total == 0 {
                    break
                }
                // 设备可能会自动继续吐出下一批通知，先短暂等待追加帧
                let moreFrames = await collectBufferedCommands(timeout: 1.0, stopWhenCount: nil)
                for (cmd, payload) in moreFrames where cmd == R1Constants.CommandID.sessionList.rawValue {
                    if let page = R1Protocol.parseSessionList(payload) {
                        for item in page.items {
                            bySessionID[item.sessionId] = item
                        }
                    }
                }
                if bySessionID.count >= total {
                    break
                }
                if addedThisRound == 0 {
                    break
                }
                nextStart = Int32(bySessionID.count)
            } else {
                break
            }
        }

        if !receivedAnyListPage {
            if (isDeviceRecording || !statusConfirmed) && !receivedRawListFrame {
                log("⚠️ SESSION_LIST 未收到回包（设备可能正在录音或通信繁忙），保留当前缓存列表", level: .warning)
                return
            }
            // 空闲态无文件时，实机固件对 SESSION_LIST 可能返回空包或不回包，应正确清空列表
            remoteFiles = []
            log("读取到 0 个录音文件")
            return
        }

        remoteFiles = bySessionID.values.sorted { $0.sessionId > $1.sessionId }
        let sampleSids = remoteFiles.prefix(3).map { "\($0.sessionId)(\($0.displayTitle))" }.joined(separator: ", ")
        log("读取到 \(remoteFiles.count) 个录音文件" + (expectedTotal.map { "（设备总计 \($0)）" } ?? "") + (sampleSids.isEmpty ? "" : " [\(sampleSids)]"))
    }

    func setUSBMode(_ enable: Bool) async {
        guard isReady else { return }
        log("-> 发送 ENABLE_USB=\(enable ? 1 : 0)")
        let frames = (try? await sendAndCollect(R1Protocol.buildEnableUSB(enable), waitForCmd: R1Constants.CommandID.enableUSB.rawValue, timeout: 3.5)) ?? []
        if let payload = frames.first(where: { $0.0 == R1Constants.CommandID.enableUSB.rawValue })?.1,
           let status = R1Protocol.parseEnableUSB(payload) {
            usbStatus = status
            if status.isEnabled {
                log("<- U 盘模式已开启（注意：此状态下设备无法开始录音）", level: .warning)
                statusBanner = "U 盘模式已开启，插数据线连接电脑可访问存储；需录音时请先关闭 U 盘模式"
            } else {
                log("<- U 盘模式已关闭，录音功能恢复正常", level: .success)
                statusBanner = "已退出 U 盘模式"
            }
        } else {
            log("未收到 ENABLE_USB 回包", level: .warning)
        }
    }

    func openWifiHotspot() async -> (status: Int, credentials: R1WifiCredentials)? {
        guard isReady else { return nil }
        log("-> 发送 WIFI_OPEN (01 0A 00) 请求开启设备热点...")
        let frames = (try? await sendAndCollect(R1Protocol.buildWifiOpen(), waitForCmd: R1Constants.CommandID.wifiOpen.rawValue, timeout: 5.0)) ?? []
        guard let payload = frames.first(where: { $0.0 == R1Constants.CommandID.wifiOpen.rawValue })?.1,
              let st = R1Protocol.parseWifiOpen(payload) else {
            log("未收到 WIFI_OPEN 回包", level: .warning)
            return nil
        }
        let creds = R1Protocol.deriveWifiCredentials(ssn: ssnInfo, deviceName: connectedDeviceName, bleName: connectedDeviceName)
        wifiCredentials = creds
        if st == 0 {
            log("<- 热点已开启！SSID=\(creds.ssid) 密码=\(creds.password)", level: .success)
        } else {
            log("<- 开启热点返回状态 status=\(st)", level: .warning)
        }
        return (st, creds)
    }

    func startRemoteRecording() async {
        guard isReady else { return }
        if usbStatus?.isEnabled == true {
            log("检测到当前处于 U 盘模式，先自动退出 U 盘模式再开始录音...", level: .warning)
            await setUSBMode(false)
        }
        await syncTime()
        log("-> 发送开始录音 (cmd=20)")
        let frames = (try? await sendAndCollect(R1Protocol.buildRecordingStart(), waitForCmd: R1Constants.CommandID.recordingStartFromDevice.rawValue, timeout: 3.0)) ?? []
        if frames.contains(where: { $0.0 == R1Constants.CommandID.recordingStartFromDevice.rawValue }) {
            isDeviceRecording = true
            log("<- 录音已开始", level: .success)
        } else {
            log("未收到开始录音回包（请确认硬件电量及当前不在 U 盘模式）", level: .warning)
        }
    }

    func stopRemoteRecording() async {
        guard isReady else { return }
        log("-> 发送结束录音 (cmd=23)")
        _ = try? await sendAndCollect(R1Protocol.buildRecordingEnd(), waitForCmd: R1Constants.CommandID.recordingEnd.rawValue, timeout: 3.5)
        isDeviceRecording = false
        log("<- 录音已结束，正在刷新文件列表...", level: .success)
        try? await Task.sleep(nanoseconds: 700_000_000)
        await refreshDeviceStatus()
        await refreshFileList()
    }

    func removeCachedRemoteFiles(sessionIds: Set<Int32>) {
        guard !sessionIds.isEmpty else { return }
        remoteFiles.removeAll { sessionIds.contains($0.sessionId) }
    }

    @discardableResult
    private func sendDeleteSingleFile(_ file: R1RemoteFile) async -> Bool {
        log("-> 删除设备录音 session=\(file.sessionId)")
        let frames = (try? await sendAndCollect(
            R1Protocol.buildDeleteRecording(sessionId: file.sessionId),
            waitForCmd: R1Constants.CommandID.receiveFileDelete.rawValue,
            timeout: 3.5
        )) ?? []
        let confirmed = frames.contains(where: { $0.0 == R1Constants.CommandID.receiveFileDelete.rawValue })
        if confirmed {
            log("<- 删除指令已确认 (session=\(file.sessionId))", level: .success)
            remoteFiles.removeAll { $0.sessionId == file.sessionId }
        } else {
            log("未收到删除确认回包 (session=\(file.sessionId))，稍后刷新核对", level: .warning)
        }
        return confirmed
    }

    func deleteRemoteFile(_ file: R1RemoteFile) async {
        guard isReady else { return }
        _ = await sendDeleteSingleFile(file)
        try? await Task.sleep(nanoseconds: 200_000_000)
        await refreshDeviceStatus()
        await refreshFileList()
    }

    func deleteRemoteFiles(_ files: [R1RemoteFile], progress: ((Int, Int) -> Void)? = nil) async -> Int {
        guard isReady, !files.isEmpty else { return 0 }
        let total = files.count
        var deletedCount = 0
        for (idx, file) in files.enumerated() {
            guard isReady else { break }
            progress?(idx + 1, total)
            if await sendDeleteSingleFile(file) {
                deletedCount += 1
            }
            if idx + 1 < total {
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        await refreshDeviceStatus()
        await refreshFileList()
        return deletedCount
    }

    /// 危险/排障操作：向设备发送 UNBIND (01 05 00 01)。
    /// 实测 UNBIND 不受鉴权保护、会强制断开连接，并可能因固件隐私策略清空设备录音。
    func manualForceUnbind() async {
        guard let peripheral = connectedPeripheral, writeCharacteristic != nil else {
            statusBanner = "请先连接设备（哪怕握手失败停留在已连接状态）再执行解绑"
            return
        }
        log("⚠️ 正在发送强制解绑 UNBIND (01 05 00 01)...", level: .warning)
        writeCommandWithoutResponse(R1Protocol.buildUnbind())
        statusBanner = "已发送 UNBIND，设备将自动断开；请等待 1～2 秒后点击「重新连接」"
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        centralManager.cancelPeripheralConnection(peripheral)
    }

    // MARK: - BLE 分片下载（FILE_HEADER cmd=28 + 通道 0x02）

    func downloadFile(_ file: R1RemoteFile) async -> URL? {
        guard isReady, file.fileSize > 0 else { return nil }
        let total = Int(file.fileSize)
        downloadCancelled = false
        lastDownloadCancelled = false
        downloadingSessionId = file.sessionId
        downloadBytesReceived = 0
        downloadBytesTotal = total
        downloadSpeedKBps = 0
        statusBanner = nil

        activeDownload = ActiveDownload(
            sessionId: file.sessionId,
            totalSize: total
        )

        let startedAt = Date()
        log("开始下载 \(file.displayTitle) (\(R1Formatters.formatBytes(Int64(total))))...")

        var pos = 0
        let chunkSize = R1Constants.downloadChunkSize

        while pos < total && !downloadCancelled {
            let end = min(pos + chunkSize, total)
            if isCovered(range: pos..<end) {
                pos = end
                continue
            }

            var attempt = 0
            while attempt < 2 && !isCovered(range: pos..<end) && !downloadCancelled {
                attempt += 1
                let req = R1Protocol.buildFileHeaderRequest(
                    sessionId: file.sessionId,
                    startOffset: Int32(pos),
                    endOffset: Int32(end)
                )
                if let active = activeDownload {
                    active.lastPacketTime = Date()
                }
                writeCommandWithoutResponse(req)

                let deadline = Date().addingTimeInterval(10.0)
                while !downloadCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    guard let current = activeDownload else { break }
                    let elapsed = max(0.1, Date().timeIntervalSince(startedAt))
                    downloadBytesReceived = current.receivedUniqueCount
                    downloadSpeedKBps = Double(current.receivedUniqueCount) / elapsed / 1024.0

                    if isCovered(range: pos..<end) {
                        break
                    }
                    if Date().timeIntervalSince(current.lastPacketTime) > 2.5 {
                        log("区间 \(pos)-\(end) 第 \(attempt) 次等待超时，重试...", level: .warning)
                        break
                    }
                }
            }
            pos = end
        }

        guard let finalState = activeDownload else {
            activeDownload = nil
            downloadingSessionId = nil
            return nil
        }
        activeDownload = nil
        downloadingSessionId = nil

        if downloadCancelled {
            writeCommandWithoutResponse(R1Protocol.buildStopFileTransfer())
            log("下载已取消", level: .warning)
            return nil
        }

        let rawData = Data(finalState.buffer)
        let missing = total - finalState.receivedUniqueCount
        let elapsed = max(0.1, Date().timeIntervalSince(startedAt))
        let speed = Double(total) / elapsed / 1024.0

        do {
            let savedURL = try AudioPlayerManager.saveRecordingData(
                rawData,
                suggestedBaseName: file.suggestedFilenameBase
            )
            log(
                String(format: "下载完成：%@（耗时 %.1fs，%.1f KB/s，缺失 %d B）",
                       savedURL.lastPathComponent, elapsed, speed, missing),
                level: missing == 0 ? .success : .warning
            )
            statusBanner = "已保存：\(savedURL.lastPathComponent)" + (missing > 0 ? "（缺失 \(missing) 字节）" : "")
            onFileSaved?(savedURL)
            return savedURL
        } catch {
            log("保存文件失败：\(error.localizedDescription)", level: .error)
            statusBanner = "保存文件失败：\(error.localizedDescription)"
            return nil
        }
    }

    func cancelDownload() {
        downloadCancelled = true
        lastDownloadCancelled = true
    }

    private func isCovered(range: Range<Int>) -> Bool {
        guard let covered = activeDownload?.covered else { return false }
        let upper = min(range.upperBound, covered.count)
        let lower = max(0, range.lowerBound)
        guard lower < upper else { return true }
        for i in lower..<upper where !covered[i] {
            return false
        }
        return true
    }

    // MARK: - BLE 底层收发辅助

    var isReady: Bool {
        connectionState == .ready && connectedPeripheral != nil && writeCharacteristic != nil
    }

    var hasActiveLink: Bool {
        connectedPeripheral != nil
    }

    private func resetSessionData(keepDiscovery: Bool) {
        if !keepDiscovery {
            discoveredDevices.removeAll()
            peripheralsByID.removeAll()
        }
        writeCharacteristic = nil
        notifyCharacteristic = nil
        connectedPeripheral = nil
        ssnInfo = nil
        handshakeResult = nil
        batteryPercent = nil
        storageSpace = nil
        usbStatus = nil
        wifiCredentials = nil
        remoteFiles = []
        isDeviceRecording = false
        statusConfirmed = false
        maxWriteLength = 0
        downloadingSessionId = nil
        activeDownload = nil

        if let cont = pendingNotifyReadyContinuation {
            pendingNotifyReadyContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        drainWaitersWithEmpty()
    }

    private func enableNotificationsAndWait() async throws {
        guard let peripheral = connectedPeripheral, let notifyChar = notifyCharacteristic else {
            throw NSError(domain: "R1", code: 10, userInfo: [NSLocalizedDescriptionKey: "未找到 Notify 特征 2BB0"])
        }
        if notifyChar.isNotifying { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pendingNotifyReadyContinuation = cont
            peripheral.setNotifyValue(true, for: notifyChar)
        }
    }

    private func writeCommandWithoutResponse(_ data: Data) {
        guard let peripheral = connectedPeripheral, let writeChar = writeCharacteristic else { return }
        peripheral.writeValue(data, for: writeChar, type: .withoutResponse)
    }

    private func sendAndCollect(_ data: Data, waitForCmd: UInt16?, timeout: TimeInterval) async throws -> [(UInt16, Data)] {
        guard connectedPeripheral != nil, writeCharacteristic != nil else {
            throw NSError(domain: "R1", code: 11, userInfo: [NSLocalizedDescriptionKey: "蓝牙未连接"])
        }
        commandBuffer.removeAll()
        writeCommandWithoutResponse(data)
        return await collectBufferedCommands(timeout: timeout, stopWhenCount: waitForCmd)
    }

    private func collectBufferedCommands(timeout: TimeInterval, stopWhenCount targetCmd: UInt16?) async -> [(UInt16, Data)] {
        if let target = targetCmd, commandBuffer.contains(where: { $0.0 == target }) {
            let snapshot = commandBuffer
            commandBuffer.removeAll()
            return snapshot
        }

        let waiterID = UUID()
        return await withCheckedContinuation { cont in
            pendingCommandWaiters.append(CommandWaiter(id: waiterID, cmdId: targetCmd, continuation: cont))
            Task { [weak self] in
                let ns = UInt64(max(0.1, timeout) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                guard let self else { return }
                if let idx = self.pendingCommandWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let waiter = self.pendingCommandWaiters.remove(at: idx)
                    let snapshot = self.commandBuffer
                    self.commandBuffer.removeAll()
                    waiter.continuation.resume(returning: snapshot)
                }
            }
        }
    }

    private func drainWaitersWithEmpty() {
        let copy = pendingCommandWaiters
        pendingCommandWaiters.removeAll()
        for w in copy {
            w.continuation.resume(returning: [])
        }
    }

    private func handleIncomingData(_ raw: Data) {
        switch R1Protocol.decodePacket(raw) {
        case .audio(let chunk):
            guard let active = activeDownload, chunk.sessionId == active.sessionId else { return }
            let start = chunk.offset
            let end = min(start + chunk.payload.count, active.totalSize)
            if start < end {
                let copyLen = end - start
                chunk.payload.withUnsafeBytes { ptr in
                    guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<copyLen {
                        let dst = start + i
                        active.buffer[dst] = base[i]
                        if !active.covered[dst] {
                            active.covered[dst] = true
                            active.receivedUniqueCount += 1
                        }
                    }
                }
                active.lastPacketTime = Date()
            }

        case .command(let cmdId, let payload, _):
            commandBuffer.append((cmdId, payload))

            // 实时同步被动推送的状态通知
            let payloadHex = payload.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
            if cmdId == R1Constants.CommandID.battery.rawValue, let batt = R1Protocol.parseBattery(payload) {
                batteryPercent = batt
            } else if cmdId == R1Constants.CommandID.recordingStartFromDevice.rawValue {
                isDeviceRecording = true
                statusConfirmed = true
                log("<- 设备推送开始录音 (cmd=24) hex=[\(payloadHex)]", level: .info)
            } else if cmdId == R1Constants.CommandID.recordingEnd.rawValue
                        || cmdId == R1Constants.CommandID.sendFileDeleteOrStopRec.rawValue {
                isDeviceRecording = false
                statusConfirmed = true
                log("<- 设备推送停止录音 (cmd=\(cmdId)) hex=[\(payloadHex)]", level: .success)
                if pendingCommandWaiters.isEmpty {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        await self?.refreshDeviceStatus()
                        await self?.refreshFileList()
                    }
                }
            } else if cmdId == R1Constants.CommandID.recordingPause.rawValue
                        || cmdId == R1Constants.CommandID.recordingResume.rawValue
                        || cmdId == R1Constants.CommandID.sceneChangeNotice.rawValue {
                log("<- 设备推送事件 cmd=\(cmdId) hex=[\(payloadHex)]", level: .info)
            }

            if let idx = pendingCommandWaiters.firstIndex(where: { $0.cmdId == cmdId || $0.cmdId == nil }) {
                let waiter = pendingCommandWaiters.remove(at: idx)
                let snapshot = commandBuffer
                commandBuffer.removeAll()
                waiter.continuation.resume(returning: snapshot)
            }

        case .unknown:
            break
        }
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension R1BluetoothManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch state {
            case .poweredOn:
                self.isBluetoothPoweredOn = true
                self.bluetoothAuthorizationText = "蓝牙已开启"
            case .poweredOff:
                self.isBluetoothPoweredOn = false
                self.bluetoothAuthorizationText = "系统蓝牙已关闭"
            case .unauthorized:
                self.isBluetoothPoweredOn = false
                self.bluetoothAuthorizationText = "未授予蓝牙权限，请前往系统设置开启"
            case .unsupported:
                self.isBluetoothPoweredOn = false
                self.bluetoothAuthorizationText = "当前设备不支持低功耗蓝牙"
            default:
                self.isBluetoothPoweredOn = false
                self.bluetoothAuthorizationText = "蓝牙状态准备中..."
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let id = peripheral.identifier
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let has1910 = serviceUUIDs.contains(R1Constants.serviceUUID)
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let mfgBytes = mfgData.map { [UInt8]($0) } ?? []
        let hasJieliMfg = mfgBytes.count >= 2 && (
            (mfgBytes[0] == R1Constants.mfgCompanyBytesLE[0] && mfgBytes[1] == R1Constants.mfgCompanyBytesLE[1]) ||
            (mfgBytes[0] == R1Constants.mfgCompanyBytesBE[0] && mfgBytes[1] == R1Constants.mfgCompanyBytesBE[1])
        )
        let mfgHex = mfgBytes.prefix(6).map { String(format: "%02x", $0) }.joined()
        let rssiValue = RSSI.intValue

        Task { @MainActor [weak self] in
            guard let self else { return }
            let prefixMatch = R1Constants.validNamePrefixes.contains { localName.hasPrefix($0) }
            let isSavedMatch = !self.savedPeripheralID.isEmpty && id.uuidString == self.savedPeripheralID
            let matched = prefixMatch || has1910 || hasJieliMfg || isSavedMatch

            guard self.scanAllDevices || matched else { return }

            self.peripheralsByID[id] = peripheral
            let displayName = localName.isEmpty ? "未知设备 (\(id.uuidString.prefix(6)))" : localName
            let item = DiscoveredR1Device(
                id: id,
                name: displayName,
                rssi: rssiValue,
                hasService1910: has1910,
                hasJieliMfg: hasJieliMfg,
                mfgHex: mfgHex
            )

            if let existing = self.discoveredDevices.firstIndex(where: { $0.id == id }) {
                self.discoveredDevices[existing] = item
            } else {
                self.discoveredDevices.append(item)
                self.log("发现设备：\(displayName) RSSI=\(rssiValue)")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.log("底层链路已建立，正在发现 GATT 服务...")
            peripheral.discoverServices([R1Constants.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? "连接失败"
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resetSessionData(keepDiscovery: true)
            self.connectionState = .failed(msg)
            self.statusBanner = msg
            self.log("连接失败：\(msg)", level: .error)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let errMsg = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            let wasReady = self.connectionState == .ready
            self.downloadCancelled = true
            self.resetSessionData(keepDiscovery: true)
            self.connectionState = .idle
            if let errMsg {
                self.log("蓝牙连接已断开：\(errMsg)", level: wasReady ? .warning : .info)
            } else {
                self.log("蓝牙连接已断开")
            }
        }
    }
}

extension R1BluetoothManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        let errText = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let errText {
                self.connectionState = .failed("服务发现失败：\(errText)")
                return
            }
            if let target = services.first(where: { $0.uuid == R1Constants.serviceUUID }) {
                peripheral.discoverCharacteristics([R1Constants.writeUUID, R1Constants.notifyUUID], for: target)
            } else {
                self.connectionState = .failed("未找到 0x1910 录音笔主服务")
                self.log("未在设备上找到服务 UUID 00001910", level: .error)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        let errText = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let errText {
                self.connectionState = .failed("特征发现失败：\(errText)")
                return
            }
            for ch in chars {
                if ch.uuid == R1Constants.writeUUID {
                    self.writeCharacteristic = ch
                } else if ch.uuid == R1Constants.notifyUUID {
                    self.notifyCharacteristic = ch
                }
            }
            self.maxWriteLength = peripheral.maximumWriteValueLength(for: .withoutResponse)
            self.log("特征已就绪（单次无应答上限 \(self.maxWriteLength)B），开始握手...")

            guard self.writeCharacteristic != nil, self.notifyCharacteristic != nil else {
                self.connectionState = .failed("缺少 2BB1 写特征或 2BB0 通知特征")
                return
            }
            await self.runPostDiscoveryHandshake()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let err = error
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let cont = self.pendingNotifyReadyContinuation {
                self.pendingNotifyReadyContinuation = nil
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume()
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        let copy = Data(value)
        Task { @MainActor [weak self] in
            self?.handleIncomingData(copy)
        }
    }
}
