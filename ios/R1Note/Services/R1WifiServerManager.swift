import Combine
import Darwin
import Foundation
import Network
import UIKit

/// O(1) 区间覆盖追踪器（用于磁盘流式大文件下载与持久化断点续传）
private final class ReceivedIntervalTracker {
    let totalSize: Int
    private(set) var intervals: [(start: Int, end: Int)] = []
    private(set) var uniqueBytes: Int = 0

    init(totalSize: Int, initialIntervals: [(Int, Int)] = []) {
        self.totalSize = totalSize
        for (s, e) in initialIntervals {
            _ = add(start: s, end: e)
        }
    }

    /// 合并已接收区间 [start, end)，返回本次新增的唯一字节数
    @discardableResult
    func add(start rawStart: Int, end rawEnd: Int) -> Int {
        let s = max(0, rawStart)
        let e = min(totalSize, rawEnd)
        guard s < e else { return 0 }

        // 常见快路径：顺序追加到末尾区间
        if let last = intervals.last {
            if s == last.end {
                intervals[intervals.count - 1] = (last.start, e)
                let delta = e - s
                uniqueBytes += delta
                return delta
            }
            if s > last.end {
                intervals.append((s, e))
                let delta = e - s
                uniqueBytes += delta
                return delta
            }
        } else {
            intervals.append((s, e))
            let delta = e - s
            uniqueBytes += delta
            return delta
        }

        // 通用路径：乱序或重叠分片合并
        var merged: [(start: Int, end: Int)] = []
        merged.reserveCapacity(intervals.count + 1)
        var ns = s
        var ne = e
        var inserted = false
        for iv in intervals {
            if iv.end < ns {
                merged.append(iv)
            } else if iv.start > ne {
                if !inserted {
                    merged.append((ns, ne))
                    inserted = true
                }
                merged.append(iv)
            } else {
                ns = min(ns, iv.start)
                ne = max(ne, iv.end)
            }
        }
        if !inserted {
            merged.append((ns, ne))
        }
        let oldUnique = uniqueBytes
        let newUnique = merged.reduce(0) { $0 + ($1.end - $1.start) }
        intervals = merged
        uniqueBytes = newUnique
        return max(0, newUnique - oldUnique)
    }

    var firstMissingOffset: Int? {
        guard totalSize > 0 else { return nil }
        guard let first = intervals.first else { return 0 }
        if first.start > 0 { return 0 }
        if first.end < totalSize { return first.end }
        return nil
    }

    var isComplete: Bool {
        uniqueBytes >= totalSize && firstMissingOffset == nil
    }

    func serializedPairs() -> [[Int]] {
        intervals.map { [$0.start, $0.end] }
    }
}

/// 磁盘流式下载会话（全程仅在后台 ioQueue 访问，彻底消除主线程 128MB CoW 拷贝与内存暴涨）
private final class DiskDownloadSession {
    struct PartialMeta: Codable {
        let sessionId: Int32
        let totalSize: Int
        let intervals: [[Int]]
        let updatedAt: TimeInterval
    }

    let sessionId: Int32
    let totalSize: Int
    let partURL: URL
    let metaURL: URL
    let fileHandle: FileHandle
    let tracker: ReceivedIntervalTracker
    let startedAt: Date
    let initialResumedBytes: Int
    var lastPacketTime: Date
    var lastProgressPushTime: Date
    var lastMetaFlushBytes: Int
    var loggedFirstChunk: Bool = false

    init(sessionId: Int32, totalSize: Int, partialsDir: URL) throws {
        self.sessionId = sessionId
        self.totalSize = totalSize
        self.partURL = partialsDir.appendingPathComponent("r1_part_\(sessionId).part")
        self.metaURL = partialsDir.appendingPathComponent("r1_part_\(sessionId).meta.json")

        let fm = FileManager.default
        var restoredIntervals: [(Int, Int)] = []
        if fm.fileExists(atPath: partURL.path),
           let metaData = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder().decode(PartialMeta.self, from: metaData),
           meta.sessionId == sessionId,
           meta.totalSize == totalSize,
           let attrs = try? fm.attributesOfItem(atPath: partURL.path),
           let diskSize = (attrs[.size] as? NSNumber)?.intValue,
           diskSize <= totalSize {
            restoredIntervals = meta.intervals.compactMap { pair in
                guard pair.count == 2, pair[0] >= 0, pair[1] > pair[0], pair[1] <= diskSize else { return nil }
                return (pair[0], pair[1])
            }
        }

        if restoredIntervals.isEmpty {
            try? fm.removeItem(at: partURL)
            try? fm.removeItem(at: metaURL)
            fm.createFile(atPath: partURL.path, contents: nil)
        }

        self.fileHandle = try FileHandle(forUpdating: partURL)
        self.tracker = ReceivedIntervalTracker(totalSize: totalSize, initialIntervals: restoredIntervals)
        self.initialResumedBytes = tracker.uniqueBytes
        let now = Date()
        self.startedAt = now
        self.lastPacketTime = now
        self.lastProgressPushTime = .distantPast
        self.lastMetaFlushBytes = tracker.uniqueBytes
    }

    func writeChunk(offset: Int, data: Data) -> (unique: Int, newlyAdded: Int, isComplete: Bool) {
        let end = min(offset + data.count, totalSize)
        guard offset >= 0, offset < end else {
            return (tracker.uniqueBytes, 0, tracker.isComplete)
        }
        let n = end - offset
        let slice = n == data.count ? data : data.prefix(n)
        do {
            try fileHandle.seek(toOffset: UInt64(offset))
            try fileHandle.write(contentsOf: slice)
        } catch {
            return (tracker.uniqueBytes, 0, false)
        }
        let added = tracker.add(start: offset, end: end)
        lastPacketTime = Date()
        if tracker.uniqueBytes - lastMetaFlushBytes >= 1_048_576 {
            flushMeta()
        }
        return (tracker.uniqueBytes, added, tracker.isComplete)
    }

    func flushMeta() {
        lastMetaFlushBytes = tracker.uniqueBytes
        let meta = PartialMeta(
            sessionId: sessionId,
            totalSize: totalSize,
            intervals: tracker.serializedPairs(),
            updatedAt: Date().timeIntervalSince1970
        )
        if let encoded = try? JSONEncoder().encode(meta) {
            try? encoded.write(to: metaURL, options: .atomic)
        }
    }

    func closeHandle() {
        try? fileHandle.synchronize()
        try? fileHandle.close()
    }

    func removePartialMetadata() {
        try? FileManager.default.removeItem(at: metaURL)
    }
}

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
    /// 专用后台串行 I/O 队列：WebSocket 收发与大文件磁盘写入全部离主线程执行，防止主线程阻塞导致 TCP 断流
    private let ioQueue = DispatchQueue(label: "com.r1note.wifi.io", qos: .userInitiated)

    // 以下状态仅在 ioQueue 访问
    nonisolated(unsafe) private var listener: NWListener?
    nonisolated(unsafe) private var activeConnection: NWConnection?
    nonisolated(unsafe) private var pendingMessageBuffer = Data()
    nonisolated(unsafe) private var currentRawToken: String = R1Constants.defaultRawToken
    nonisolated(unsafe) private var currentDirectToken: Bool = false
    nonisolated(unsafe) private var ioAuthenticated: Bool = false
    nonisolated(unsafe) private var lastAuthSentAt: Date?
    nonisolated(unsafe) private var authReplyCount: Int = 0
    nonisolated(unsafe) private var ioSession: DiskDownloadSession?
    nonisolated(unsafe) private var ioDownloadCancelled: Bool = false
    nonisolated(unsafe) private var ioRoundCompletion: ((Result<Void, Error>) -> Void)?
    nonisolated(unsafe) private var ioListCompletion: ((Result<(Int, [R1RemoteFile]), Error>) -> Void)?
    nonisolated(unsafe) private var ioDeleteCompletion: ((Bool) -> Void)?
    nonisolated(unsafe) private var ioStopCompletion: (() -> Void)?

    private nonisolated static var partialsDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("R1WifiPartials", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private nonisolated static func cleanupExpiredPartials(maxAgeDays: Double = 7.0) {
        let fm = FileManager.default
        let dir = partialsDirectory
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-maxAgeDays * 86400.0)
        for url in urls {
            if let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, mod < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    private nonisolated func postLog(_ msg: String, _ level: R1LogEntry.Level = .info) {
        Task { @MainActor [weak self] in
            self?.onLog?(msg, level)
        }
    }

    func startListening(rawToken: String, directToken: Bool) {
        localIPs = Self.localIPv4Addresses()
        let ipsSnapshot = localIPs

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.currentRawToken = rawToken
            self.currentDirectToken = directToken

            if self.listener != nil {
                self.postLog("[Wi-Fi] 8081 服务已在监听中（IP: \(ipsSnapshot.joined(separator: ", "))）", .info)
                return
            }

            do {
                let wsOptions = NWProtocolWebSocket.Options()
                wsOptions.autoReplyPing = true
                wsOptions.maximumMessageSize = 4 * 1024 * 1024
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

                guard let nwPort = NWEndpoint.Port(rawValue: self.port) else { return }
                let newListener = try NWListener(using: params, on: nwPort)

                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.isListening = true
                            self.localIPs = Self.localIPv4Addresses()
                            self.statusBanner = "已监听本地端口 8081，请在系统「无线局域网」连入录音卡热点"
                            self.onLog?("[Wi-Fi] WebSocket 服务已启动，监听端口 \(self.port)", .success)
                        }
                    case .failed(let err):
                        let desc = err.localizedDescription
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.isListening = false
                            self.statusBanner = "Wi-Fi 监听启动失败：\(desc)"
                            self.onLog?("[Wi-Fi] 服务失败：\(desc)", .error)
                            self.stopServer()
                        }
                    case .cancelled:
                        Task { @MainActor [weak self] in
                            self?.isListening = false
                        }
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.ioAcceptConnection(conn)
                }

                newListener.start(queue: self.ioQueue)
                self.listener = newListener
            } catch {
                let desc = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.statusBanner = "无法监听端口 8081：\(desc)"
                    self?.onLog?("[Wi-Fi] 启动监听失败：\(desc)", .error)
                }
            }
        }
    }

    func stopServer() {
        UIApplication.shared.isIdleTimerDisabled = false
        lastDownloadCancelled = true
        downloadingSessionId = nil
        isListening = false
        isClientConnected = false
        isAuthenticated = false
        peerDescription = ""
        remoteFiles = []
        statusBanner = nil

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.ioDownloadCancelled = true
            if let sess = self.ioSession {
                sess.flushMeta()
                sess.closeHandle()
                self.ioSession = nil
            }
            if let rc = self.ioRoundCompletion {
                self.ioRoundCompletion = nil
                rc(.failure(CancellationError()))
            }
            if let lc = self.ioListCompletion {
                self.ioListCompletion = nil
                lc(.failure(CancellationError()))
            }
            if let dc = self.ioDeleteCompletion {
                self.ioDeleteCompletion = nil
                dc(false)
            }
            if let sc = self.ioStopCompletion {
                self.ioStopCompletion = nil
                sc()
            }
            self.activeConnection?.cancel()
            self.activeConnection = nil
            self.listener?.cancel()
            self.listener = nil
            self.ioAuthenticated = false
        }
        onLog?("[Wi-Fi] 本地 8081 服务已关闭", .info)
    }

    func stopDeviceWifi() async {
        if isAuthenticated {
            onLog?("[Wi-Fi] -> 发送退出热点指令 (cmder=4)...", .info)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                ioQueue.async { [weak self] in
                    guard let self else { cont.resume(); return }
                    self.ioStopCompletion = { cont.resume() }
                    self.ioSendFrame(cmder: 4, jsonDict: ["status": 1])
                    self.ioQueue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        if let sc = self?.ioStopCompletion {
                            self?.ioStopCompletion = nil
                            sc()
                        }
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
            ioQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.ioListCompletion = { res in cont.resume(with: res) }
                self.ioSendFrame(cmder: 11, jsonDict: ["uid": 0, "start": start, "single": 0])
                self.ioQueue.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                    if let lc = self?.ioListCompletion {
                        self?.ioListCompletion = nil
                        lc(.failure(NSError(domain: "R1Wifi", code: 1, userInfo: [NSLocalizedDescriptionKey: "列表请求超时"])))
                    }
                }
            }
        }
    }

    func downloadFile(_ file: R1RemoteFile) async -> URL? {
        guard isAuthenticated, file.fileSize > 0 else { return nil }
        let total = Int(file.fileSize)
        lastDownloadCancelled = false
        downloadingSessionId = file.sessionId
        downloadBytesTotal = total
        downloadSpeedKBps = 0
        statusBanner = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            downloadingSessionId = nil
        }

        // 清理 7 天前残留缓存并创建/恢复磁盘断点会话
        let sessionResult: Result<DiskDownloadSession, Error> = await withCheckedContinuation { cont in
            ioQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: .failure(CancellationError()))
                    return
                }
                Self.cleanupExpiredPartials()
                self.ioDownloadCancelled = false
                do {
                    let sess = try DiskDownloadSession(sessionId: file.sessionId, totalSize: total, partialsDir: Self.partialsDirectory)
                    self.ioSession = sess
                    cont.resume(returning: .success(sess))
                } catch {
                    cont.resume(returning: .failure(error))
                }
            }
        }

        let session: DiskDownloadSession
        switch sessionResult {
        case .success(let s): session = s
        case .failure(let err):
            onLog?("[Wi-Fi] 创建下载缓存失败：\(err.localizedDescription)", .error)
            statusBanner = "无法创建下载缓存：\(err.localizedDescription)"
            return nil
        }

        let resumedBytes = session.initialResumedBytes
        downloadBytesReceived = resumedBytes
        if resumedBytes > 0 {
            onLog?(
                "[Wi-Fi] 检测到断点缓存（已收 \(R1Formatters.formatBytes(Int64(resumedBytes))) / \(R1Formatters.formatBytes(Int64(total)))），自动续传 \(file.displayTitle)...",
                .info
            )
        } else {
            onLog?("[Wi-Fi] 开始高速下载 \(file.displayTitle) (\(R1Formatters.formatBytes(Int64(total))))...", .info)
        }

        let maxConsecutiveStalls = 6
        let stallTimeoutSec: TimeInterval = 8.0
        var consecutiveStalls = 0
        var fatalErrorText: String?

        while true {
            let stepInfo: (cancelled: Bool, connected: Bool, missingOffset: Int?, uniqueBytes: Int) = await withCheckedContinuation { cont in
                ioQueue.async { [weak self] in
                    guard let self, let sess = self.ioSession else {
                        cont.resume(returning: (true, false, nil, 0))
                        return
                    }
                    cont.resume(returning: (
                        self.ioDownloadCancelled,
                        self.ioAuthenticated && self.activeConnection != nil,
                        sess.tracker.firstMissingOffset,
                        sess.tracker.uniqueBytes
                    ))
                }
            }

            if stepInfo.cancelled || stepInfo.missingOffset == nil { break }
            if !stepInfo.connected {
                fatalErrorText = "Wi-Fi 连接已断开"
                break
            }

            let startOffset = stepInfo.missingOffset!
            let bytesBeforeRound = stepInfo.uniqueBytes

            let roundResult: Result<Void, Error> = await withCheckedContinuation { cont in
                ioQueue.async { [weak self] in
                    guard let self, let sess = self.ioSession else {
                        cont.resume(returning: .failure(CancellationError()))
                        return
                    }
                    guard self.ioAuthenticated, self.activeConnection != nil else {
                        cont.resume(returning: .failure(NSError(domain: "R1Wifi", code: 2, userInfo: [NSLocalizedDescriptionKey: "Wi-Fi 连接已断开"])))
                        return
                    }
                    sess.lastPacketTime = Date()
                    self.ioRoundCompletion = { res in cont.resume(returning: res) }
                    self.ioSendFrame(cmder: 12, jsonDict: [
                        "session": Int(file.sessionId),
                        "scene": 0,
                        "start": startOffset,
                        "end": total
                    ])

                    // 后台停顿监测定时器
                    let timer = DispatchSource.makeTimerSource(queue: self.ioQueue)
                    timer.schedule(deadline: .now() + 0.3, repeating: 0.3)
                    timer.setEventHandler { [weak self, weak sess] in
                        guard let self, let sess, self.ioRoundCompletion != nil else {
                            timer.cancel()
                            return
                        }
                        if self.ioDownloadCancelled {
                            timer.cancel()
                            self.ioSendFrame(cmder: 9, jsonDict: ["session": Int(file.sessionId), "scene": 0])
                            if let rc = self.ioRoundCompletion {
                                self.ioRoundCompletion = nil
                                rc(.failure(CancellationError()))
                            }
                            return
                        }
                        if !self.ioAuthenticated || self.activeConnection == nil {
                            timer.cancel()
                            if let rc = self.ioRoundCompletion {
                                self.ioRoundCompletion = nil
                                rc(.failure(NSError(domain: "R1Wifi", code: 2, userInfo: [NSLocalizedDescriptionKey: "Wi-Fi 连接已断开"])))
                            }
                            return
                        }
                        if Date().timeIntervalSince(sess.lastPacketTime) > stallTimeoutSec {
                            timer.cancel()
                            if let rc = self.ioRoundCompletion {
                                self.ioRoundCompletion = nil
                                rc(.success(()))
                            }
                        }
                    }
                    timer.resume()
                }
            }

            if case .failure(let err) = roundResult {
                if !(err is CancellationError) {
                    fatalErrorText = err.localizedDescription
                }
                break
            }

            // 本轮结束后检查是否完成或需要续传
            let afterRound: (cancelled: Bool, connected: Bool, missingOffset: Int?, uniqueBytes: Int) = await withCheckedContinuation { cont in
                ioQueue.async { [weak self] in
                    guard let self, let sess = self.ioSession else {
                        cont.resume(returning: (true, false, nil, 0))
                        return
                    }
                    sess.flushMeta()
                    cont.resume(returning: (
                        self.ioDownloadCancelled,
                        self.ioAuthenticated && self.activeConnection != nil,
                        sess.tracker.firstMissingOffset,
                        sess.tracker.uniqueBytes
                    ))
                }
            }

            if afterRound.cancelled || afterRound.missingOffset == nil { break }
            if !afterRound.connected {
                fatalErrorText = "Wi-Fi 连接已断开"
                break
            }

            if afterRound.uniqueBytes > bytesBeforeRound {
                // 本轮有实际字节推进，重置连续停顿计数
                consecutiveStalls = 0
            } else {
                consecutiveStalls += 1
            }

            if consecutiveStalls > maxConsecutiveStalls {
                fatalErrorText = "连续 \(maxConsecutiveStalls) 次续传无响应"
                break
            }

            let nextOffset = afterRound.missingOffset!
            onLog?(
                "[Wi-Fi] 接收停顿，发送 cmder=9 从偏移 \(nextOffset)（已收 \(R1Formatters.formatBytes(Int64(afterRound.uniqueBytes)))）续传（\(max(1, consecutiveStalls))/\(maxConsecutiveStalls)）...",
                .warning
            )
            ioQueue.async { [weak self] in
                self?.ioSendFrame(cmder: 9, jsonDict: ["session": Int(file.sessionId), "scene": 0])
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        // 收尾：刷盘、关闭文件句柄并校验完整性
        let finalSummary: (cancelled: Bool, uniqueBytes: Int, isComplete: Bool, partURL: URL, startedAt: Date) = await withCheckedContinuation { cont in
            ioQueue.async { [weak self] in
                guard let self, let sess = self.ioSession else {
                    cont.resume(returning: (true, 0, false, Self.partialsDirectory, Date()))
                    return
                }
                sess.flushMeta()
                sess.closeHandle()
                let res = (
                    self.ioDownloadCancelled,
                    sess.tracker.uniqueBytes,
                    sess.tracker.isComplete,
                    sess.partURL,
                    sess.startedAt
                )
                if res.2 {
                    sess.removePartialMetadata()
                }
                self.ioSession = nil
                cont.resume(returning: res)
            }
        }

        if finalSummary.cancelled {
            onLog?(
                "[Wi-Fi] 下载已暂停（已缓存 \(R1Formatters.formatBytes(Int64(finalSummary.uniqueBytes))) / \(R1Formatters.formatBytes(Int64(total)))，再次点击可断点续传）",
                .warning
            )
            return nil
        }

        let elapsed = max(0.05, Date().timeIntervalSince(finalSummary.startedAt))
        let newlyReceived = max(0, finalSummary.uniqueBytes - resumedBytes)
        let speed = Double(newlyReceived) / elapsed / 1024.0

        // 绝不把缺失字节的残缺文件当“下载完成”保存！保留 .part 断点供下次续传
        guard finalSummary.isComplete else {
            let missing = max(0, total - finalSummary.uniqueBytes)
            let reason = fatalErrorText ?? "接收中断"
            let pct = Int((Double(finalSummary.uniqueBytes) / Double(max(1, total)) * 100.0).rounded())
            onLog?(
                "[Wi-Fi] 传输中断未完成（\(reason)）：已缓存 \(R1Formatters.formatBytes(Int64(finalSummary.uniqueBytes))) / \(R1Formatters.formatBytes(Int64(total)))（\(pct)%），缺失 \(missing) B；重新点击下载将自动断点续传",
                .error
            )
            statusBanner = "传输中断（已缓存 \(pct)%），重新点击下载将自动断点续传"
            return nil
        }

        do {
            let savedURL = try AudioPlayerManager.saveRecordingFile(
                from: finalSummary.partURL,
                suggestedBaseName: file.suggestedFilenameBase
            )
            downloadBytesReceived = total
            downloadSpeedKBps = speed
            onLog?(
                String(format: "[Wi-Fi] 下载完成：%@（耗时 %.1fs，%.1f KB/s，完整校验 0 B 缺失）",
                       savedURL.lastPathComponent, elapsed, speed),
                .success
            )
            statusBanner = String(format: "Wi-Fi 下载完成：%@ (%.1f KB/s)", savedURL.lastPathComponent, speed)
            onFileSaved?(savedURL)
            return savedURL
        } catch {
            onLog?("[Wi-Fi] 保存文件失败：\(error.localizedDescription)", .error)
            statusBanner = "保存文件失败：\(error.localizedDescription)"
            return nil
        }
    }

    func cancelDownload() {
        lastDownloadCancelled = true
        ioQueue.async { [weak self] in
            self?.ioDownloadCancelled = true
        }
    }

    @discardableResult
    private func sendDeleteSingleFile(_ file: R1RemoteFile) async -> Bool {
        guard isAuthenticated else { return false }
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            ioQueue.async { [weak self] in
                guard let self else { cont.resume(returning: false); return }
                self.ioDeleteCompletion = { res in cont.resume(returning: res) }
                self.ioSendFrame(cmder: 14, jsonDict: ["session": Int(file.sessionId), "scene": 0])
                self.ioQueue.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    if let dc = self?.ioDeleteCompletion {
                        self?.ioDeleteCompletion = nil
                        dc(false)
                    }
                }
            }
        }
        if ok {
            remoteFiles.removeAll { $0.sessionId == file.sessionId }
        }
        onLog?(ok ? "[Wi-Fi] 删除已确认 (session=\(file.sessionId))" : "[Wi-Fi] 未收到删除确认，刷新核实", ok ? .success : .warning)
        return ok
    }

    func deleteRemoteFile(_ file: R1RemoteFile) async {
        guard isAuthenticated else { return }
        _ = await sendDeleteSingleFile(file)
        try? await Task.sleep(nanoseconds: 200_000_000)
        await refreshFileList()
    }

    func deleteRemoteFiles(_ files: [R1RemoteFile], progress: ((Int, Int) -> Void)? = nil) async -> Int {
        guard isAuthenticated, !files.isEmpty else { return 0 }
        let total = files.count
        var deletedCount = 0
        for (idx, file) in files.enumerated() {
            guard isAuthenticated else { break }
            progress?(idx + 1, total)
            if await sendDeleteSingleFile(file) {
                deletedCount += 1
            }
            if idx + 1 < total {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        await refreshFileList()
        return deletedCount
    }

    // MARK: - 后台 ioQueue WebSocket 连接与消息处理

    private nonisolated func ioAcceptConnection(_ conn: NWConnection) {
        if let prev = activeConnection, prev !== conn {
            prev.cancel()
        }
        activeConnection = conn
        ioAuthenticated = false
        pendingMessageBuffer.removeAll(keepingCapacity: false)
        lastAuthSentAt = nil
        authReplyCount = 0
        let peerDesc = "\(conn.endpoint)"

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isAuthenticated = false
            self.isClientConnected = false
            self.peerDescription = peerDesc
        }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.activeConnection === conn else { return }
            switch state {
            case .ready:
                Task { @MainActor [weak self] in
                    self?.isClientConnected = true
                }
                self.postLog("[Wi-Fi] 录音卡已接入 WebSocket (\(peerDesc))，等待握手...", .info)
                self.ioReceiveNextMessage(on: conn)
            case .failed(let err):
                self.ioHandleDisconnect(conn, reason: err.localizedDescription)
            case .cancelled:
                self.ioHandleDisconnect(conn, reason: nil)
            default:
                break
            }
        }
        conn.start(queue: ioQueue)
    }

    private nonisolated func ioHandleDisconnect(_ conn: NWConnection, reason: String?) {
        guard activeConnection === conn else { return }
        activeConnection = nil
        ioAuthenticated = false

        if let sess = ioSession {
            sess.flushMeta()
        }
        if let rc = ioRoundCompletion {
            ioRoundCompletion = nil
            rc(.failure(NSError(domain: "R1Wifi", code: 2, userInfo: [NSLocalizedDescriptionKey: reason ?? "Wi-Fi 连接已断开"])))
        }
        if let lc = ioListCompletion {
            ioListCompletion = nil
            lc(.failure(NSError(domain: "R1Wifi", code: 2, userInfo: [NSLocalizedDescriptionKey: reason ?? "Wi-Fi 连接已断开"])))
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isClientConnected = false
            self.isAuthenticated = false
            self.peerDescription = ""
            if let reason {
                self.onLog?("[Wi-Fi] 录音卡断开连接：\(reason)", .warning)
            } else {
                self.onLog?("[Wi-Fi] 录音卡已断开", .info)
            }
        }
    }

    private nonisolated func ioReceiveNextMessage(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, isComplete, error in
            guard let self, self.activeConnection === conn else { return }
            if let err = error {
                self.ioHandleDisconnect(conn, reason: err.localizedDescription)
                return
            }
            let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if let opcode = wsMeta?.opcode, opcode == .close {
                self.postLog("[Wi-Fi] <- 收到 WebSocket Close 帧", .warning)
                conn.cancel()
                return
            }
            if let content, !content.isEmpty {
                self.pendingMessageBuffer.append(content)
            }
            if isComplete && !self.pendingMessageBuffer.isEmpty {
                let fullMsg = self.pendingMessageBuffer
                self.pendingMessageBuffer.removeAll(keepingCapacity: true)
                self.ioHandleIncomingFrame(fullMsg, opcode: wsMeta?.opcode)
            }
            if self.activeConnection === conn {
                self.ioReceiveNextMessage(on: conn)
            }
        }
    }

    private nonisolated func ioSendFrame(cmder: UInt16, jsonDict: [String: Any]? = nil, binData: Data? = nil) {
        guard let conn = activeConnection else { return }
        let jsonStr = jsonDict.flatMap { R1WifiFrame.encodeJSON($0) }
        let payload = R1WifiFrame.encode(cmder: cmder, jsonString: jsonStr, binData: binData)
        if cmder != 3 {
            let hexPreview = payload.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
            postLog("[Wi-Fi] -> tx cmder=\(cmder) len=\(payload.count) json=\(jsonStr ?? "nil") hex=[\(hexPreview)]", .info)
        }
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "r1wifi", metadata: [meta])
        conn.send(content: payload, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] err in
            if let err {
                self?.postLog("[Wi-Fi] 发送失败 (cmder=\(cmder))：\(err.localizedDescription)", .error)
            }
        })
    }

    private nonisolated func ioSendText(_ text: String) {
        guard let conn = activeConnection else { return }
        let payload = Data(text.utf8)
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "r1wifi-text", metadata: [meta])
        conn.send(content: payload, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private nonisolated func jsonInt(_ dict: [String: Any]?, _ key: String) -> Int? {
        guard let dict else { return nil }
        if let n = dict[key] as? NSNumber { return n.intValue }
        let lower = key.lowercased()
        for (k, v) in dict where k.lowercased() == lower {
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String, let i = Int(s) { return i }
        }
        return nil
    }

    private nonisolated func jsonInt32(_ dict: [String: Any]?, _ key: String) -> Int32? {
        jsonInt(dict, key).map { Int32($0) }
    }

    private nonisolated func token16String() -> String {
        let tokData = R1Protocol.buildToken16Bytes(token: currentRawToken, useDirectTokenBytes: currentDirectToken)
        let trimmed = tokData.prefix { $0 != 0x00 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private nonisolated func ioHandleIncomingFrame(_ raw: Data, opcode: NWProtocolWebSocket.Opcode?) {
        // 处理实机固件发来的文本心跳（例如 "client ping"）——在后台队列即时回复，绝不被主线程阻塞
        if opcode == .text || raw == Data("client ping".utf8) {
            let text = String(data: raw, encoding: .utf8) ?? ""
            if text.lowercased().contains("ping") {
                ioSendText("server pong")
                return
            }
            postLog("[Wi-Fi] <- 收到文本帧 op=\(String(describing: opcode)) txt=[\(text)]", .info)
            return
        }

        guard let decoded = R1WifiFrame.decode(raw) else {
            let hexPreview = raw.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            let textPreview = String(data: raw.prefix(120), encoding: .utf8) ?? ""
            postLog("[Wi-Fi] <- 无法解析帧 len=\(raw.count) op=\(String(describing: opcode)) hex=[\(hexPreview)] txt=[\(textPreview)]", .warning)
            return
        }
        let cmder = decoded.cmder
        let js = decoded.json

        if cmder != 13 && cmder != 3 {
            let hexPreview = raw.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
            let jsonDesc = js.flatMap { R1WifiFrame.encodeJSON($0) } ?? "nil"
            postLog("[Wi-Fi] <- rx ver=\(decoded.version) cmder=\(cmder) len=\(raw.count) json=\(jsonDesc) bin=\(decoded.binData.count)B hex=[\(hexPreview)]", .info)
        }

        switch cmder {
        case 2:
            if let authStatus = jsonInt(js, "status") {
                if !ioAuthenticated {
                    ioAuthenticated = true
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isAuthenticated = true
                        self.statusBanner = "Wi-Fi 高速通道已就绪！可直接高速导出 MP3 录音"
                        self.onLog?("[Wi-Fi] <- 收到 cmder=2 鉴权结果 Status=\(authStatus)，尝试拉取文件列表...", .success)
                        await self.refreshFileList()
                    }
                }
                return
            }

            if let last = lastAuthSentAt, Date().timeIntervalSince(last) < 1.5 {
                authReplyCount += 1
                if authReplyCount <= 3 {
                    postLog("[Wi-Fi] 忽略 1.5s 内重复 cmder=2（防止死循环，已收到 \(authReplyCount + 1) 次）", .warning)
                }
                return
            }
            let tok = token16String()
            let stamp = Int(Date().timeIntervalSince1970)
            lastAuthSentAt = Date()
            authReplyCount = 0
            postLog("[Wi-Fi] <- 收到 cmder=2，发送 Token 鉴权 (tokLen=\(tok.count))...", .info)
            ioSendFrame(cmder: 2, jsonDict: ["token": tok, "stamp": stamp])

        case 1:
            ioAuthenticated = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAuthenticated = true
                self.statusBanner = "Wi-Fi 高速通道已就绪！可直接高速导出 MP3 录音"
                self.onLog?("[Wi-Fi] <- 收到 cmder=1 握手成功！", .success)
                await self.refreshFileList()
            }

        case 3:
            ioSendFrame(cmder: 3)

        case 4:
            if let sc = ioStopCompletion {
                ioStopCompletion = nil
                sc()
            }

        case 11:
            let count = jsonInt(js, "count") ?? 0
            let items = R1WifiFrame.parseSessionItems(binData: decoded.binData)
            postLog("[Wi-Fi] <- 收到文件列表页：count=\(count), items=\(items.count)", .info)
            if let lc = ioListCompletion {
                ioListCompletion = nil
                lc(.success((count, items)))
            }

        case 12:
            let status = jsonInt(js, "status") ?? 0
            if status != 0, let rc = ioRoundCompletion {
                ioRoundCompletion = nil
                rc(.failure(NSError(domain: "R1Wifi", code: status, userInfo: [NSLocalizedDescriptionKey: "设备返回错误 status=\(status)"])))
            }

        case 13:
            guard let sess = ioSession,
                  let sid = jsonInt32(js, "session"),
                  let off = jsonInt(js, "offset"),
                  sid == sess.sessionId,
                  off >= 0 else { return }
            if !sess.loggedFirstChunk {
                sess.loggedFirstChunk = true
                let jsonDesc = js.flatMap { R1WifiFrame.encodeJSON($0) } ?? "nil"
                postLog("[Wi-Fi] <- 首片 cmder=13 json=\(jsonDesc) bin=\(decoded.binData.count)B", .info)
            }
            let declaredLen = jsonInt(js, "length") ?? decoded.binData.count
            let chunkLen = min(declaredLen, decoded.binData.count)
            let chunkData = chunkLen == decoded.binData.count ? decoded.binData : decoded.binData.prefix(chunkLen)
            let (unique, _, isComplete) = sess.writeChunk(offset: off, data: chunkData)

            // 节流 UI 进度更新（每 150ms 推送一次主线程，避免 4000+ 次无谓重绘）
            let now = Date()
            if isComplete || now.timeIntervalSince(sess.lastProgressPushTime) >= 0.15 {
                sess.lastProgressPushTime = now
                let elapsed = max(0.05, now.timeIntervalSince(sess.startedAt))
                let delta = max(0, unique - sess.initialResumedBytes)
                let speed = Double(delta) / elapsed / 1024.0
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.downloadBytesReceived = unique
                    self.downloadSpeedKBps = speed
                }
            }

            if isComplete, let rc = ioRoundCompletion {
                ioRoundCompletion = nil
                rc(.success(()))
            }

        case 14:
            let status = jsonInt(js, "status") ?? -1
            if let dc = ioDeleteCompletion {
                ioDeleteCompletion = nil
                dc(status == 0)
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
