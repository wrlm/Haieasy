import CryptoKit
import Foundation

// MARK: - 解析结果模型

struct R1SSNInfo: Equatable {
    let rawSSN: String
    let deviceName: String
    let deviceSecret: String
    let versionFlag: String
    let firmwareVersion: String
    let isBind: Int
}

struct R1HandshakeResult: Equatable {
    let status: Int
    let timezone: Int16
    let trailingByte: UInt8?
    var isSuccess: Bool { status == 0 }
}

struct R1StorageSpace: Equatable {
    let totalBytes: UInt32
    let freeBytes: UInt32
    var usedBytes: UInt32 {
        totalBytes >= freeBytes ? (totalBytes - freeBytes) : 0
    }
}

struct R1USBStatus: Equatable {
    let result: UInt8
    let usbConfig: UInt8
    let usbmsCtl: UInt8
    var isEnabled: Bool { usbmsCtl == 1 }
}

struct R1RemoteFile: Identifiable, Equatable, Hashable {
    let sessionId: Int32
    let fileSize: UInt32
    let attr: UInt16

    var id: Int32 { sessionId }

    var recordedDate: Date? {
        if sessionId > 1_000_000_000 && sessionId < 2_100_000_000 {
            return Date(timeIntervalSince1970: TimeInterval(sessionId))
        }
        return nil
    }

    var displayTitle: String {
        if let date = recordedDate {
            return R1Formatters.displayDate.string(from: date)
        }
        return "录音 #\(sessionId)"
    }

    var suggestedFilenameBase: String {
        if let date = recordedDate {
            return "R1_\(R1Formatters.fileDate.string(from: date))_\(sessionId)"
        }
        return "R1_\(sessionId)"
    }
}

struct R1SessionListPage: Equatable {
    let uid: Int32
    let totals: UInt16
    let start: UInt16
    let items: [R1RemoteFile]
}

struct R1AudioChunk {
    let sessionId: Int32
    let offset: Int
    let payload: Data
}

enum R1Packet {
    case command(cmdId: UInt16, payload: Data, raw: Data)
    case audio(R1AudioChunk)
    case unknown(Data)
}

// MARK: - 协议编解码

enum R1Protocol {
    static func mapToChar(_ byteVal: Int) -> Character {
        let v = (byteVal & 0xFF) % 62
        if v < 10 {
            return Character(UnicodeScalar(48 + v)!)
        } else if v < 36 {
            return Character(UnicodeScalar(65 + v - 10)!)
        } else {
            return Character(UnicodeScalar(97 + v - 36)!)
        }
    }

    /// 对应 DeviceBindManager.calculateAuthCodeFullMixed：
    /// (deviceCode[1] ^ companyCode[0]) * 17 + (deviceCode[0] ^ companyCode[1]) * 7
    static func calcProductCode(deviceName: String, companyCode: String = R1Constants.defaultCompanyCode) -> String {
        let snChars = Array(deviceName.utf8)
        let compChars = Array(companyCode.utf8)
        guard snChars.count >= 2, compChars.count >= 2 else { return "" }

        let snLast2 = Array(snChars.suffix(2))
        let b0 = Int(snLast2[1] ^ compChars[0])
        let b1 = Int(snLast2[0] ^ compChars[1])
        let val = (b0 * 17 + b1 * 7) % 0xFFFF
        return String([mapToChar((val >> 8) & 0xFF), mapToChar(val & 0xFF)])
    }

    static func md5Mid16(_ text: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let start = hex.index(hex.startIndex, offsetBy: 8)
        let end = hex.index(hex.startIndex, offsetBy: 24)
        return String(hex[start..<end])
    }

    /// 构造 16 字节鉴权 Token：
    /// - useDirectTokenBytes = false（默认，对应 V2 SDK）：MD5(rawToken)[8..<24]
    /// - useDirectTokenBytes = true：直接使用已有 16 字节字符串（不足右侧补 '0'）
    static func buildToken16Bytes(token: String, useDirectTokenBytes: Bool) -> Data {
        let str16: String
        if useDirectTokenBytes {
            if token.isEmpty {
                str16 = String(repeating: "0", count: 16)
            } else if token.count <= 16 {
                str16 = token + String(repeating: "0", count: 16 - token.count)
            } else {
                str16 = md5Mid16(token)
            }
        } else {
            str16 = token.isEmpty ? String(repeating: "0", count: 16) : md5Mid16(token)
        }
        var bytes = Array(str16.utf8.prefix(16))
        while bytes.count < 16 {
            bytes.append(0x00)
        }
        return Data(bytes)
    }

    // MARK: 构包（全部小端序）

    private static func commandHeader(_ cmd: R1Constants.CommandID) -> Data {
        var data = Data([R1Constants.Channel.command.rawValue])
        appendUInt16LE(&data, cmd.rawValue)
        return data
    }

    static func buildHandshakeStep1() -> Data {
        var data = commandHeader(.handshake)
        data.append(contentsOf: [0x02, 0x01, 0x00])
        return data
    }

    static func buildHandshakeStep2(rawToken: String, deviceName: String, useDirectTokenBytes: Bool = false) -> Data {
        var data = commandHeader(.handshake)
        data.append(contentsOf: [0x02, 0x01, 0x01])
        data.append(buildToken16Bytes(token: rawToken, useDirectTokenBytes: useDirectTokenBytes))

        let pc = calcProductCode(deviceName: deviceName)
        if !pc.isEmpty {
            let pcBytes = Array(pc.utf8.prefix(2))
            data.append(contentsOf: pcBytes)
            if pcBytes.count < 2 {
                data.append(contentsOf: repeatElement(UInt8(0x00), count: 2 - pcBytes.count))
            }
        } else {
            data.append(contentsOf: repeatElement(UInt8(0x00), count: 9))
        }

        data.append(0x04)
        data.append(contentsOf: "note".utf8)
        return data
    }

    static func buildUnbind() -> Data {
        var data = commandHeader(.unbind)
        data.append(0x01)
        return data
    }

    static func buildBatteryQuery() -> Data {
        commandHeader(.battery)
    }

    static func buildStatusQuery() -> Data {
        commandHeader(.status)
    }

    static func buildSystemSpaceQuery() -> Data {
        commandHeader(.systemSpace)
    }

    static func buildTimeSync(date: Date = Date(), timeZone: TimeZone = .current) -> Data {
        var data = commandHeader(.time)
        let unixSeconds = UInt32(max(0, Int64(date.timeIntervalSince1970)))
        let tzHours = Int8(clamping: Int(round(Double(timeZone.secondsFromGMT(for: date)) / 3600.0)))
        appendUInt32LE(&data, unixSeconds)
        data.append(UInt8(bitPattern: tzHours))
        return data
    }

    static func buildEnableUSB(_ enable: Bool) -> Data {
        var data = commandHeader(.enableUSB)
        data.append(enable ? 0x01 : 0x00)
        return data
    }

    static func buildSessionList(start: Int32 = 0, single: Int32 = 0) -> Data {
        var data = commandHeader(.sessionList)
        appendInt32LE(&data, start)
        appendInt32LE(&data, single)
        data.append(0x00)
        return data
    }

    static func buildFileHeaderRequest(sessionId: Int32, startOffset: Int32, endOffset: Int32) -> Data {
        var data = commandHeader(.fileHeader)
        appendInt32LE(&data, sessionId)
        appendInt32LE(&data, startOffset)
        appendInt32LE(&data, endOffset)
        data.append(0x00)
        return data
    }

    static func buildStopFileTransfer() -> Data {
        commandHeader(.sendStopTransformFile)
    }

    static func buildRecordingStart() -> Data {
        commandHeader(.recordingStartFromApp)
    }

    static func buildRecordingEnd() -> Data {
        commandHeader(.recordingEnd)
    }

    static func buildDeleteRecording(sessionId: Int32) -> Data {
        var data = commandHeader(.sendFileDeleteOrStopRec)
        appendInt32LE(&data, sessionId)
        return data
    }

    static func buildWifiOpen() -> Data {
        commandHeader(.wifiOpen)
    }

    // MARK: 拆包

    static func decodePacket(_ raw: Data) -> R1Packet {
        guard let first = raw.first else { return .unknown(raw) }
        if first == R1Constants.Channel.command.rawValue, raw.count >= 3 {
            let cmd = readUInt16LE(raw, at: 1)
            let payload = raw.subdata(in: 3..<raw.count)
            return .command(cmdId: cmd, payload: payload, raw: raw)
        } else if first == R1Constants.Channel.audio.rawValue, raw.count >= 11 {
            let sid = readInt32LE(raw, at: 1)
            let offset = Int(readInt32LE(raw, at: 5))
            let len = Int(readUInt16LE(raw, at: 9))
            let endIdx = min(11 + len, raw.count)
            guard endIdx >= 11, offset >= 0 else { return .unknown(raw) }
            return .audio(R1AudioChunk(sessionId: sid, offset: offset, payload: raw.subdata(in: 11..<endIdx)))
        }
        return .unknown(raw)
    }

    static func parseSSN(_ payload: Data) -> R1SSNInfo? {
        guard payload.count >= 56 else { return nil }
        let ssnField = payload.subdata(in: 0..<56)
        let trimmed = ssnField.prefix { $0 != 0x00 }
        let rawSSN = String(data: Data(trimmed), encoding: .utf8) ?? ""
        let parts = rawSSN.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        let devName = parts.first.map(String.init) ?? ""
        let devSecret = parts.count > 1 ? String(parts[1]) : ""

        let verFlag: String = payload.count > 56
            ? String(UnicodeScalar(payload[56]))
            : "?"
        let fwVer: String = payload.count >= 60
            ? "\(payload[57]).\(payload[58]).\(payload[59])"
            : "0.0.0"
        let isBind: Int = payload.count > 60 ? Int(payload[60]) : -1

        return R1SSNInfo(
            rawSSN: rawSSN,
            deviceName: devName,
            deviceSecret: devSecret,
            versionFlag: verFlag,
            firmwareVersion: fwVer,
            isBind: isBind
        )
    }

    static func parseHandshake(_ payload: Data) -> R1HandshakeResult? {
        guard !payload.isEmpty else { return nil }
        let status = Int(payload[0])
        let tz: Int16 = payload.count >= 3 ? readInt16LE(payload, at: 1) : 0
        let trailing: UInt8? = payload.count >= 4 ? payload.last : nil
        return R1HandshakeResult(status: status, timezone: tz, trailingByte: trailing)
    }

    static func parseBattery(_ payload: Data) -> Int? {
        guard payload.count >= 2, payload[0] == 0 else { return nil }
        return Int(payload[1])
    }

    static func parseSystemSpace(_ payload: Data) -> R1StorageSpace? {
        guard payload.count >= 8 else { return nil }
        let total = readUInt32LE(payload, at: 0)
        let free = readUInt32LE(payload, at: 4)
        return R1StorageSpace(totalBytes: total, freeBytes: free)
    }

    static func parseEnableUSB(_ payload: Data) -> R1USBStatus? {
        guard payload.count >= 3 else { return nil }
        return R1USBStatus(result: payload[0], usbConfig: payload[1], usbmsCtl: payload[2])
    }

    static func parseSessionList(_ payload: Data) -> R1SessionListPage? {
        guard payload.count >= 8 else { return nil }
        let uid = readInt32LE(payload, at: 0)
        let totals = readUInt16LE(payload, at: 4)
        let start = readUInt16LE(payload, at: 6)

        var items: [R1RemoteFile] = []
        var offset = 8
        while offset + 10 <= payload.count {
            let sid = readInt32LE(payload, at: offset)
            let size = readUInt32LE(payload, at: offset + 4)
            let attr = readUInt16LE(payload, at: offset + 8)
            items.append(R1RemoteFile(sessionId: sid, fileSize: size, attr: attr))
            offset += 10
        }
        return R1SessionListPage(uid: uid, totals: totals, start: start, items: items)
    }

    static func isLikelyMP3(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        return data[0] == 0xFF && (data[1] & 0xE0) == 0xE0
    }

    // MARK: 小端序辅助

    static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func appendInt32LE(_ data: inout Data, _ value: Int32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let b0 = UInt16(data[data.startIndex + offset])
        let b1 = UInt16(data[data.startIndex + offset + 1])
        return b0 | (b1 << 8)
    }

    static func readInt16LE(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, at: offset))
    }

    static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        let b0 = UInt32(data[s])
        let b1 = UInt32(data[s + 1]) << 8
        let b2 = UInt32(data[s + 2]) << 16
        let b3 = UInt32(data[s + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    static func readInt32LE(_ data: Data, at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32LE(data, at: offset))
    }
}

enum R1Formatters {
    static let displayDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static let fileDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    static func formatBytes(_ count: Int64) -> String {
        if count < 1024 {
            return "\(count) B"
        } else if count < 1024 * 1024 {
            return String(format: "%.1f KB", Double(count) / 1024.0)
        } else {
            return String(format: "%.2f MB", Double(count) / (1024.0 * 1024.0))
        }
    }
}
