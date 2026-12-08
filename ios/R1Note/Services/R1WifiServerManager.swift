import Combine
import Darwin
import Foundation
import Network
import UIKit

@MainActor
final class R1WifiServerManager: ObservableObject {
    @Published var isListening: Bool = false
    @Published var isClientConnected: Bool = false
    @Published var isAuthenticated: Bool = false
    @Published var peerDescription: String = ""
    @Published var localIPs: [String] = []

    @Published var remoteFiles: [R1RemoteFile] = []
    @Published var isLoadingFiles: Bool = false

    @Published var downloadingSessionId: Int32?
    @Published var downloadBytesReceived: Int = 0
    @Published var downloadBytesTotal: Int = 0
    @Published var downloadSpeedKBps: Double = 0
    @Published var lastDownloadCancelled: Bool = false
    @Published var statusBanner: String?

    var onLog: ((String, R1LogEntry.Level) -> Void)?
    var onFileSaved: ((URL) -> Void)?

    private let port: UInt16 = 8081
    private var listener: NWListener?
    private var activeConnection: NWConnection?

    private var currentRawToken: String = R1Constants.defaultRawToken
    private var currentDirectToken: Bool = false

    private var listContinuation: CheckedContinuation<(Int, [R1RemoteFile]), Error>?
    private var deleteContinuation: CheckedContinuation<Bool, Never>?
    private var stopContinuation: CheckedContinuation<Void, Never>?

    private struct ActiveDownload {
        let sessionId: Int32
        let totalSize: Int
        var buffer: [UInt8]
        var covered: [Bool]
        var receivedUniqueCount: Int
        var startedAt: Date
        var lastPacketTime: Date
        var finishContinuation: CheckedContinuation<Void, Error>?
    }
    private var activeDownload: ActiveDownload?
    private var downloadCancelled = false
    private var pendingMessageBuffer = Data()
    private var lastAuthSentAt: Date?
    private var authReplyCount: Int = 0
    private var loggedFirstChunkForCurrentDownload = false

    func startListening(rawToken: String, directToken: Bool) {
        currentRawToken = rawToken
        currentDirectToken = directToken
        localIPs = Self.localIPv4Addresses()

        if listener != nil {
            onLog?("[Wi-Fi] 8081 服务已在监听中（IP: \(localIPs.joined(separator: ", "))）", .info)
            return
        }

        do {
            let wsOptions = NWProtocolWebSocket.Options()
            wsOptions.autoReplyPing = true
            wsOptions.maximumMessageSize = 4 * 1024 * 1024
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let newListener = try NWListener(using: params, on: nwPort)

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isListening = true
                        self.localIPs = Self.localIPv4Addresses()
                        self.statusBanner = "已监听本地端口 8081，请在系统「无线局域网」连入录音卡热点"
                        self.onLog?("[Wi-Fi] WebSocket 服务已启动，监听端口 \(self.port)", .success)
                    case .failed(let err):
                        self.isListening = false
                        self.statusBanner = "Wi-Fi 监听启动失败：\(err.localizedDescription)"
                        self.onLog?("[Wi-Fi] 服务失败：\(err.localizedDescription)", .error)
                        self.stopServer()
                    case .cancelled:
                        self.isListening = false
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                Task { @MainActor [weak self] in
                    self?.acceptConnection(conn)
                }
            }

            newListener.start(queue: .main)
            listener = newListener
        } catch {
            statusBanner = "无法监听端口 8081：\(error.localizedDescription)"
            onLog?("[Wi-Fi] 启动监听失败：\(error.localizedDescription)", .error)
        }
    }

    func stopServer() {
        UIApplication.shared.isIdleTimerDisabled = false
        downloadCancelled = true
        lastDownloadCancelled = true
        activeDownload?.finishContinuation?.resume(throwing: CancellationError())
        activeDownload = nil
        downloadingSessionId = nil

        listContinuation?.resume(throwing: CancellationError())
        listContinuation = nil
        deleteContinuation?.resume(returning: false)
        deleteContinuation = nil
        stopContinuation?.resume()
        stopContinuation = nil

        activeConnection?.cancel()
        activeConnection = nil
        listener?.cancel()
        listener = nil

        isListening = false
        isClientConnected = false
        isAuthenticated = false
        peerDescription = ""
        remoteFiles = []
        statusBanner = nil
        onLog?("[Wi-Fi] 本地 8081 服务已关闭", .info)
    }

    func stopDeviceWifi() async {
        if isAuthenticated {
            onLog?("[Wi-Fi] -> 发送退出热点指令 (cmder=4)...", .info)
            sendFrame(cmder: 4, jsonDict: ["status": 1])
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                stopContinuation = cont
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard let self else { return }
                    if let c = self.stopContinuation {
                        self.stopContinuation = nil
                        c.resume()
                    }
                }
            }
        }
        stopServer()
    }

    // MARK: - 业务请求

    func refreshFileList() async {
        guard isAuthenticated else { return }
        isLoadingFiles = true
        defer { isLoadingFiles = false }

        var bySid: [Int32: R1RemoteFile] = [:]
        var start = 0
        for _ in 0..<32 {
            do {
                let (totalCount, pageItems) = try await requestFileListPage(start: start)
                for item in pageItems {
                    bySid[item.sessionId] = item
                }
                if bySid.count >= totalCount || pageItems.isEmpty {
                    break
                }
                start = bySid.count
            } catch {
                onLog?("[Wi-Fi] 拉取列表失败：\(error.localizedDescription)", .error)
                break
            }
        }
        remoteFiles = bySid.values.sorted { $0.sessionId > $1.sessionId }
        onLog?("[Wi-Fi] 读取到 \(remoteFiles.count) 个录音文件", .success)
    }

    private func requestFileListPage(start: Int) async throws -> (Int, [R1RemoteFile]) {
        try await withCheckedThrowingContinuation { cont in
            listContinuation = cont
            sendFrame(cmder: 11, jsonDict: ["uid": 0, "start": start, "single": 0])
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self else { return }
                if let c = self.listContinuation {
                    self.listContinuation = nil
                    c.resume(throwing: NSError(domain: "R1Wifi", code: 1, userInfo: [NSLocalizedDescriptionKey: "列表请求超时"]))
                }
            }
        }
    }

    func downloadFile(_ file: R1RemoteFile) async -> URL? {
        guard isAuthenticated, file.fileSize > 0 else { return nil }
        let total = Int(file.fileSize)
        downloadCancelled = false
        lastDownloadCancelled = false
        loggedFirstChunkForCurrentDownload = false
        downloadingSessionId = file.sessionId
        downloadBytesReceived = 0
        downloadBytesTotal = total
        downloadSpeedKBps = 0
        statusBanner = nil
        UIApplication.shared.isIdleTimerDisabled = true

        activeDownload = ActiveDownload(
            sessionId: file.sessionId,
            totalSize: total,
            buffer: [UInt8](repeating: 0, count: total),
            covered: [Bool](repeating: false, count: total),
            receivedUniqueCount: 0,
            startedAt: Date(),
            lastPacketTime: Date(),
            finishContinuation: nil
        )

        onLog?("[Wi-Fi] 开始高速下载 \(file.displayTitle) (\(R1Formatters.formatBytes(Int64(total))))...", .info)

        var startOffset = 0
        var retries = 0

        do {
            while let cur = activeDownload, cur.receivedUniqueCount < total && retries < 3 && !downloadCancelled {
                var stallTask: Task<Void, Never>?
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    guard var dl = activeDownload else {
                        cont.resume()
                        return
                    }
                    dl.lastPacketTime = Date()
                    dl.finishContinuation = cont
                    activeDownload = dl

                    sendFrame(cmder: 12, jsonDict: [
                        "session": Int(file.sessionId),
                        "scene": 0,
                        "start": startOffset,
                        "end": total
                    ])

                    stallTask = Task { @MainActor [weak self] in
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            guard let self, let d = self.activeDownload, d.finishContinuation != nil else { break }
                            if self.downloadCancelled {
                                self.sendFrame(cmder: 9, jsonDict: ["session": Int(file.sessionId), "scene": 0])
                                self.activeDownload?.finishContinuation?.resume(throwing: CancellationError())
                                self.activeDownload?.finishContinuation = nil
                                break
                            }
                            if Date().timeIntervalSince(d.lastPacketTime) > 4.0 {
                                self.activeDownload?.finishContinuation?.resume()
                                self.activeDownload?.finishContinuation = nil
                                break
                            }
                        }
                    }
                }
                stallTask?.cancel()

                if downloadCancelled { break }
                if let latest = activeDownload, latest.receivedUniqueCount < total {
                    if let firstMissing = latest.covered.firstIndex(of: false) {
                        retries += 1
                        startOffset = firstMissing
                        onLog?("[Wi-Fi] 接收停顿，发送 cmder=9 从偏移 \(startOffset) 续传（\(retries)/3）...", .warning)
                        sendFrame(cmder: 9, jsonDict: ["session": Int(file.sessionId), "scene": 0])
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    } else {
                        break
                    }
                }
            }
        } catch {
            if !downloadCancelled {
                onLog?("[Wi-Fi] 下载失败：\(error.localizedDescription)", .error)
                statusBanner = "Wi-Fi 下载失败：\(error.localizedDescription)"
            }
            UIApplication.shared.isIdleTimerDisabled = false
            activeDownload = nil
            downloadingSessionId = nil
            return nil
        }

        UIApplication.shared.isIdleTimerDisabled = false
        guard let finalState = activeDownload else {
            downloadingSessionId = nil
            return nil
        }
        activeDownload = nil
        downloadingSessionId = nil

        if downloadCancelled {
            onLog?("[Wi-Fi] 下载已取消", .warning)
            return nil
        }

        let rawData = Data(finalState.buffer)
        let missing = total - finalState.receivedUniqueCount
        let elapsed = max(0.05, Date().timeIntervalSince(finalState.startedAt))
        let speed = Double(total) / elapsed / 1024.0

        do {
            let savedURL = try AudioPlayerManager.saveRecordingData(
                rawData,
                suggestedBaseName: file.suggestedFilenameBase
            )
            onLog?(
                String(format: "[Wi-Fi] 下载完成：%@（耗时 %.1fs，%.1f KB/s，缺失 %d B）",
                       savedURL.lastPathComponent, elapsed, speed, missing),
                missing == 0 ? .success : .warning
            )
            statusBanner = String(format: "Wi-Fi 下载完成：%@ (%.1f KB/s)", savedURL.lastPathComponent, speed)
            onFileSaved?(savedURL)
            return savedURL
        } catch {
            onLog?("[Wi-Fi] 保存文件失败：\(error.localizedDescription)", .error)
            return nil
        }
    }

    func cancelDownload() {
        downloadCancelled = true
        lastDownloadCancelled = true
    }

    func deleteRemoteFile(_ file: R1RemoteFile) async {
        guard isAuthenticated else { return }
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            deleteContinuation = cont
            sendFrame(cmder: 14, jsonDict: ["session": Int(file.sessionId), "scene": 0])
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self else { return }
                if let c = self.deleteContinuation {
                    self.deleteContinuation = nil
                    c.resume(returning: false)
                }
            }
        }
        onLog?(ok ? "[Wi-Fi] 删除已确认" : "[Wi-Fi] 未收到删除确认，刷新核实", ok ? .success : .warning)
        await refreshFileList()
    }

    // MARK: - WebSocket 连接与消息处理

    private func acceptConnection(_ conn: NWConnection) {
        if let prev = activeConnection, prev !== conn {
            prev.cancel()
        }
        activeConnection = conn
        isAuthenticated = false
        isClientConnected = false
        pendingMessageBuffer.removeAll(keepingCapacity: false)
        lastAuthSentAt = nil
        authReplyCount = 0
        peerDescription = "\(conn.endpoint)"

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.activeConnection === conn else { return }
                switch state {
                case .ready:
                    self.isClientConnected = true
                    self.onLog?("[Wi-Fi] 录音卡已接入 WebSocket (\(self.peerDescription))，等待握手...", .info)
                    self.receiveNextMessage(on: conn)
                case .failed(let err):
                    self.handleDisconnect(conn, reason: err.localizedDescription)
                case .cancelled:
                    self.handleDisconnect(conn, reason: nil)
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    private func handleDisconnect(_ conn: NWConnection, reason: String?) {
        guard activeConnection === conn else { return }
        activeConnection = nil
        isClientConnected = false
        isAuthenticated = false
        peerDescription = ""
        if let cont = activeDownload?.finishContinuation {
            activeDownload?.finishContinuation = nil
            cont.resume(throwing: NSError(domain: "R1Wifi", code: 2, userInfo: [NSLocalizedDescriptionKey: reason ?? "Wi-Fi 连接已断开"]))
        }
        if let reason {
            onLog?("[Wi-Fi] 录音卡断开连接：\(reason)", .warning)
        } else {
            onLog?("[Wi-Fi] 录音卡已断开", .info)
        }
    }

    private func receiveNextMessage(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, isComplete, error in
            let dataCopy = content
            let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            let errText = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.activeConnection === conn else { return }
                if let errText {
                    self.handleDisconnect(conn, reason: errText)
                    return
                }
                if let opcode = wsMeta?.opcode, opcode == .close {
                    self.onLog?("[Wi-Fi] <- 收到 WebSocket Close 帧", .warning)
                    conn.cancel()
                    return
                }
                if let dataCopy, !dataCopy.isEmpty {
                    self.pendingMessageBuffer.append(dataCopy)
                }
                if isComplete && !self.pendingMessageBuffer.isEmpty {
                    let fullMsg = self.pendingMessageBuffer
                    self.pendingMessageBuffer.removeAll(keepingCapacity: true)
                    self.handleIncomingFrame(fullMsg, opcode: wsMeta?.opcode)
                }
                if self.activeConnection === conn {
                    self.receiveNextMessage(on: conn)
                }
            }
        }
    }

    private func sendFrame(cmder: UInt16, jsonDict: [String: Any]? = nil, binData: Data? = nil) {
        guard let conn = activeConnection else { return }
        let jsonStr = jsonDict.flatMap { R1WifiFrame.encodeJSON($0) }
        let payload = R1WifiFrame.encode(cmder: cmder, jsonString: jsonStr, binData: binData)
        if cmder != 3 {
            let hexPreview = payload.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
            onLog?("[Wi-Fi] -> tx cmder=\(cmder) len=\(payload.count) json=\(jsonStr ?? "nil") hex=[\(hexPreview)]", .info)
        }
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "r1wifi", metadata: [meta])
        conn.send(content: payload, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] err in
            if let err {
                Task { @MainActor [weak self] in
                    self?.onLog?("[Wi-Fi] 发送失败 (cmder=\(cmder))：\(err.localizedDescription)", .error)
                }
            }
        })
    }

    private func sendText(_ text: String) {
        guard let conn = activeConnection else { return }
        let payload = Data(text.utf8)
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "r1wifi-text", metadata: [meta])
        conn.send(content: payload, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private func jsonInt(_ dict: [String: Any]?, _ key: String) -> Int? {
        guard let dict else { return nil }
        if let n = dict[key] as? NSNumber { return n.intValue }
        let lower = key.lowercased()
        for (k, v) in dict where k.lowercased() == lower {
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String, let i = Int(s) { return i }
        }
        return nil
    }

    private func jsonInt32(_ dict: [String: Any]?, _ key: String) -> Int32? {
        jsonInt(dict, key).map { Int32($0) }
    }

    private func token16String() -> String {
        let tokData = R1Protocol.buildToken16Bytes(token: currentRawToken, useDirectTokenBytes: currentDirectToken)
        let trimmed = tokData.prefix { $0 != 0x00 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private func handleIncomingFrame(_ raw: Data, opcode: NWProtocolWebSocket.Opcode?) {
        // 处理实机固件发来的文本心跳（例如 "client ping"）
        if opcode == .text || raw == Data("client ping".utf8) {
            let text = String(data: raw, encoding: .utf8) ?? ""
            if text.lowercased().contains("ping") {
                sendText("server pong")
                return
            }
            onLog?("[Wi-Fi] <- 收到文本帧 op=\(String(describing: opcode)) txt=[\(text)]", .info)
            return
        }

        guard let decoded = R1WifiFrame.decode(raw) else {
            let hexPreview = raw.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            let textPreview = String(data: raw.prefix(120), encoding: .utf8) ?? ""
            onLog?("[Wi-Fi] <- 无法解析帧 len=\(raw.count) op=\(String(describing: opcode)) hex=[\(hexPreview)] txt=[\(textPreview)]", .warning)
            return
        }
        let cmder = decoded.cmder
        let js = decoded.json

        if cmder != 13 && cmder != 3 {
            let hexPreview = raw.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
            let jsonDesc = js.flatMap { R1WifiFrame.encodeJSON($0) } ?? "nil"
            onLog?("[Wi-Fi] <- rx ver=\(decoded.version) cmder=\(cmder) len=\(raw.count) json=\(jsonDesc) bin=\(decoded.binData.count)B hex=[\(hexPreview)]", .info)
        }

        switch cmder {
        case 2:
            // 实机固件在鉴权后直接通过 cmder=2 返回 {"Status": 1}，而不是 cmder=1
            if let authStatus = jsonInt(js, "status") {
                if !isAuthenticated {
                    isAuthenticated = true
                    statusBanner = "Wi-Fi 高速通道已就绪！可直接高速导出 MP3 录音"
                    onLog?("[Wi-Fi] <- 收到 cmder=2 鉴权结果 Status=\(authStatus)，尝试拉取文件列表...", .success)
                    Task { await self.refreshFileList() }
                }
                return
            }

            // 设备发来 {"token":""} 请求鉴权
            if let last = lastAuthSentAt, Date().timeIntervalSince(last) < 1.5 {
                authReplyCount += 1
                if authReplyCount <= 3 {
                    onLog?("[Wi-Fi] 忽略 1.5s 内重复 cmder=2（防止死循环，已收到 \(authReplyCount + 1) 次）", .warning)
                }
                return
            }
            let tok = token16String()
            let stamp = Int(Date().timeIntervalSince1970)
            lastAuthSentAt = Date()
            authReplyCount = 0
            onLog?("[Wi-Fi] <- 收到 cmder=2，发送 Token 鉴权 (tokLen=\(tok.count))...", .info)
            sendFrame(cmder: 2, jsonDict: ["token": tok, "stamp": stamp])

        case 1:
            isAuthenticated = true
            statusBanner = "Wi-Fi 高速通道已就绪！可直接高速导出 MP3 录音"
            onLog?("[Wi-Fi] <- 收到 cmder=1 握手成功！", .success)
            Task { await self.refreshFileList() }

        case 3:
            sendFrame(cmder: 3)

        case 4:
            if let cont = stopContinuation {
                stopContinuation = nil
                cont.resume()
            }

        case 11:
            let count = jsonInt(js, "count") ?? 0
            let items = R1WifiFrame.parseSessionItems(binData: decoded.binData)
            onLog?("[Wi-Fi] <- 收到文件列表页：count=\(count), items=\(items.count)", .info)
            if let cont = listContinuation {
                listContinuation = nil
                cont.resume(returning: (count, items))
            }

        case 12:
            let status = jsonInt(js, "status") ?? 0
            if status != 0, let cont = activeDownload?.finishContinuation {
                activeDownload?.finishContinuation = nil
                cont.resume(throwing: NSError(domain: "R1Wifi", code: status, userInfo: [NSLocalizedDescriptionKey: "设备返回错误 status=\(status)"]))
            }

        case 13:
            if !loggedFirstChunkForCurrentDownload {
                loggedFirstChunkForCurrentDownload = true
                let jsonDesc = js.flatMap { R1WifiFrame.encodeJSON($0) } ?? "nil"
                onLog?("[Wi-Fi] <- 首片 cmder=13 json=\(jsonDesc) bin=\(decoded.binData.count)B", .info)
            }
            guard var dl = activeDownload,
                  let sid = jsonInt32(js, "session"),
                  let off = jsonInt(js, "offset"),
                  sid == dl.sessionId,
                  off >= 0 else { return }
            let declaredLen = jsonInt(js, "length") ?? decoded.binData.count
            let chunkLen = min(declaredLen, decoded.binData.count)
            let end = min(off + chunkLen, dl.totalSize)
            if off < end {
                let n = end - off
                decoded.binData.withUnsafeBytes { ptr in
                    guard let base = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<n {
                        let dst = off + i
                        dl.buffer[dst] = base[i]
                        if !dl.covered[dst] {
                            dl.covered[dst] = true
                            dl.receivedUniqueCount += 1
                        }
                    }
                }
                dl.lastPacketTime = Date()
                activeDownload = dl
                let elapsed = max(0.05, Date().timeIntervalSince(dl.startedAt))
                downloadBytesReceived = dl.receivedUniqueCount
                downloadSpeedKBps = Double(dl.receivedUniqueCount) / elapsed / 1024.0

                if dl.receivedUniqueCount >= dl.totalSize, let cont = dl.finishContinuation {
                    activeDownload?.finishContinuation = nil
                    cont.resume()
                }
            }

        case 14:
            let status = jsonInt(js, "status") ?? -1
            if let cont = deleteContinuation {
                deleteContinuation = nil
                cont.resume(returning: status == 0)
            }

        default:
            break
        }
    }

    static func localIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
               let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if !ip.isEmpty && !result.contains(ip) {
                        result.append(ip)
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }
}
