import Foundation
import CoreBluetooth

enum R1Constants {
    static let serviceUUID = CBUUID(string: "00001910-0000-1000-8000-00805f9b34fb")
    static let writeUUID   = CBUUID(string: "00002bb1-0000-1000-8000-00805f9b34fb")
    static let notifyUUID  = CBUUID(string: "00002bb0-0000-1000-8000-00805f9b34fb")

    static let validNamePrefixes: [String] = [
        "Haieasy",
        "REC-NOTE",
        "Nami AI Note",
        "录音笔",
        "360-AINOTE",
        "Haibot AI",
        "BOTSLAB-AINOTE"
    ]

    /// 厂商代码与默认本地接管凭证（需与桌面端 python/token.json 保持一致）
    static let defaultCompanyCode = "59"
    static let defaultRawToken    = "haieasy_local_token_2026"

    /// BLE 下载单次请求分片大小（SDK 与实机均使用 9000 字节）
    static let downloadChunkSize  = 9000
    static let mfgCompanyBytesLE: [UInt8] = [0x60, 0xF3]
    static let mfgCompanyBytesBE: [UInt8] = [0xF3, 0x60]

    enum Channel: UInt8 {
        case command = 0x01
        case audio   = 0x02
    }

    enum CommandID: UInt16 {
        case handshake                 = 1
        case ssn                       = 2
        case status                    = 3
        case time                      = 4
        case unbind                    = 5
        case systemSpace               = 6
        case resetPassword             = 7
        case generalSettings           = 8
        case battery                   = 9
        case wifiOpen                  = 10
        case sceneChangeNotice         = 11
        case enableUSB                 = 12
        case readInformation           = 13
        case recordingStartFromApp     = 20
        case recordingPause            = 21
        case recordingResume           = 22
        case recordingEnd              = 23
        case recordingStartFromDevice  = 24
        case sessionList               = 26
        case fileHeader                = 28
        case sendStopTransformFile     = 29
        case sendFileDeleteOrStopRec   = 30
        case receiveFileDelete         = 31
        case factoryReset              = 102
        case fileClear                 = 104
        case heartbeat                 = 110
    }
}
