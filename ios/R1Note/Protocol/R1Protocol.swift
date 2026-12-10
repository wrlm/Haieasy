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
    /// 固件 SYSTEM_SPACE 返回的两个 UInt32 单位为 KB（64GB 设备约 61,079,552 KB ≈ 58.25 GB）
    let totalKB: UInt32
    let freeKB: UInt32

    var totalBytes: Int64 { Int64(totalKB) * 1024 }
    var freeBytes: Int64 { Int64(freeKB) * 1024 }
    var usedBytes: Int64 {
        totalBytes >= freeBytes ? (totalBytes - freeBytes) : 0
    }
}

struct R1DeviceStatus: Equatable {
    /// 实机 STATUS (cmd=3) 9 字节状态块：
    /// - 空闲：[01 00 00 00 00 00 00 00 00]
    /// - 录音中：[03 10 00 00 00 00 01 00 00]
    let stateCode: UInt8
    let flags: UInt8
    let scene: UInt8
    let raw: Data

    var isRecording: Bool {
        stateCode == 0x03 || stateCode == 0x02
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
            // 实机固件收到 TIME (unix_utc, tz_hours) 后，以本地时钟秒数 (unix_utc + tz_hours * 3600) 作为 sessionId
            let rawSeconds = TimeInterval(sessionId)
            let approx = Date(timeIntervalSince1970: rawSeconds)
            let tzOffset = TimeInterval(TimeZone.current.secondsFromGMT(for: approx))
            return Date(timeIntervalSince1970: rawSeconds - tzOffset)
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

struct R1WifiCredentials: Equatable {
    let ssid: String
    let password: String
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

    static func deriveWifiCredentials(ssn: R1SSNInfo?, deviceName: String, bleName: String) -> R1WifiCredentials {
        let dn = (ssn?.deviceName.isEmpty == false ? ssn?.deviceName : nil) ?? deviceName
        let secret = ssn?.deviceSecret ?? ""
        let last4 = String(dn.suffix(4))
        let pw = String(dn.suffix(8))

        let ssid: String
        if secret.contains("b69bc59a4655") {
            ssid = last4.isEmpty ? (bleName.isEmpty ? "BOTSLAB-AINOTE" : bleName) : "BOTSLAB-AINOTE-\(last4)"
        } else if !last4.isEmpty {
            ssid = "Haieasy AI Note \(last4)"
        } else {
            ssid = bleName.isEmpty ? "Haieasy AI Note" : bleName
        }
        return R1WifiCredentials(ssid: ssid, password: pw)
    }

    static func parseWifiOpen(_ payload: Data) -> Int? {
        guard !payload.isEmpty else { return nil }
        return Int(payload[0])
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

    static func parseDeviceStatus(_ payload: Data) -> R1DeviceStatus? {
        guard !payload.isEmpty else { return nil }
        let state = payload[0]
        let flags = payload.count > 1 ? payload[1] : 0
        let scene = payload.count > 6 ? payload[6] : 0
        return R1DeviceStatus(stateCode: state, flags: flags, scene: scene, raw: payload)
    }

    static func parseSystemSpace(_ payload: Data) -> R1StorageSpace? {
        guard payload.count >= 8 else { return nil }
        let totalKB = readUInt32LE(payload, at: 0)
        let freeKB = readUInt32LE(payload, at: 4)
        return R1StorageSpace(totalKB: totalKB, freeKB: freeKB)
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

// MARK: - Wi-Fi WebSocket 二进制帧 (WifiDataVo)

enum R1WifiFrame {
    static func encode(cmder: UInt16, jsonString: String? = nil, binData: Data? = nil) -> Data {
        var body = Data([0x01])
        R1Protocol.appendUInt16LE(&body, cmder)

        if let js = jsonString, !js.isEmpty {
            let jb = Data(js.utf8)
            R1Protocol.appendUInt16LE(&body, UInt16(jb.count))
            body.append(jb)
        }
        if let bin = binData, !bin.isEmpty {
            body.append(bin)
        }

        let totalLen = UInt32(body.count + 3)
        var out = Data([
            UInt8(totalLen & 0xFF),
            UInt8((totalLen >> 8) & 0xFF),
            UInt8((totalLen >> 16) & 0xFF)
        ])
        out.append(body)
        return out
    }

    static func encodeJSON(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ raw: Data) -> (version: UInt8, cmder: UInt16, json: [String: Any]?, binData: Data)? {
        guard raw.count >= 6 else { return nil }
        let s = raw.startIndex
        let totalLen = Int(raw[s]) | (Int(raw[s + 1]) << 8) | (Int(raw[s + 2]) << 16)
        let version = raw[s + 3]
        let cmder = R1Protocol.readUInt16LE(raw, at: 4)

        if raw.count < 8 || totalLen <= 6 {
            return (version, cmder, nil, Data())
        }

        let jsonLen = Int(R1Protocol.readUInt16LE(raw, at: 6))
        var pos = 8
        var jsonDict: [String: Any]? = nil
        if jsonLen > 0, pos + jsonLen <= raw.count {
            let jData = raw.subdata(in: (s + pos)..<(s + pos + jsonLen))
            jsonDict = (try? JSONSerialization.jsonObject(with: jData, options: [])) as? [String: Any]
            pos += jsonLen
        }

        let endBound = min(raw.count, max(pos, totalLen))
        let binData = endBound > pos ? raw.subdata(in: (s + pos)..<(s + endBound)) : Data()
        return (version, cmder, jsonDict, binData)
    }

    static func parseSessionItems(binData: Data) -> [R1RemoteFile] {
        var items: [R1RemoteFile] = []
        var offset = 0
        while offset + 10 <= binData.count {
            let sid = R1Protocol.readInt32LE(binData, at: offset)
            let size = R1Protocol.readUInt32LE(binData, at: offset + 4)
            let attr = R1Protocol.readUInt16LE(binData, at: offset + 8)
            items.append(R1RemoteFile(sessionId: sid, fileSize: size, attr: attr))
            offset += 10
        }
        return items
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
        let kb: Double = 1024.0
        let mb: Double = 1024.0 * 1024.0
        let gb: Double = 1024.0 * 1024.0 * 1024.0
        if count < 1024 {
            return "\(count) B"
        } else if count < 1024 * 1024 {
            return String(format: "%.1f KB", Double(count) / kb)
        } else if count < 1024 * 1024 * 1024 {
            return String(format: "%.2f MB", Double(count) / mb)
        } else {
            return String(format: "%.2f GB", Double(count) / gb)
        }
    }
}
