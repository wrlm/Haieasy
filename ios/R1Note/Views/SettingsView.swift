import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @State private var showUnbindAlert = false
    @State private var copiedLogs = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("绑定 Token（默认为笔记本已接管成功的凭证）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("输入 raw_token", text: $ble.rawToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                    }

                    Toggle("直接使用 16 字节 Token（不做 MD5）", isOn: $ble.useDirectTokenBytes)

                    Button("恢复默认本地 Token (haieasy_local_token_2026)") {
                        ble.rawToken = R1Constants.defaultRawToken
                        ble.useDirectTokenBytes = false
                    }
                } header: {
                    Text("设备鉴权")
                } footer: {
                    Text("若电脑端已通过 python 工具接管过设备，请在此填入 python/token.json 中的 raw_token，即可与电脑共享同一凭证直接连接。")
                }

                Section {
                    Toggle("扫描附近全部蓝牙设备（排障用）", isOn: $ble.scanAllDevices)

                    if !ble.savedPeripheralID.isEmpty {
                        Button("清除历史设备记忆") {
                            ble.savedPeripheralID = ""
                        }
                    }
                } header: {
                    Text("扫描与连接")
                }

                Section {
                    Button(role: .destructive) {
                        showUnbindAlert = true
                    } label: {
                        Label("手动发送强制解绑 (UNBIND)", systemImage: "exclamationmark.triangle")
                    }
                } header: {
                    Text("排障工具（谨慎使用）")
                } footer: {
                    Text("仅当录音卡被未知 Token 锁死（握手返回 status=1）时才需使用。发送 UNBIND 会令设备立即断开蓝牙，且固件可能会同步清理旧绑定的设备录音。")
                }

                Section {
                    if ble.logs.isEmpty {
                        Text("暂无通信日志")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(ble.logs.reversed()) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .font(.caption)
                                    .foregroundStyle(color(for: entry.level))
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("通信日志")
                        Spacer()
                        if !ble.logs.isEmpty {
                            Button(copiedLogs ? "已复制" : "复制") {
                                let text = ble.logs.map { "\($0.time) \($0.message)" }.joined(separator: "\n")
                                UIPasteboard.general.string = text
                                copiedLogs = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                                    copiedLogs = false
                                }
                            }
                            .font(.caption)

                            Button("清空") { ble.clearLogs() }
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("设置与日志")
            .alert("确定要发送 UNBIND (01 05 00 01)？", isPresented: $showUnbindAlert) {
                Button("确认强制解绑", role: .destructive) {
                    Task { await ble.manualForceUnbind() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("发送后录音卡会断开蓝牙连接，并可能清除卡内已有录音。请先确保连接处于活动状态再执行，之后等待 2 秒重新连接。")
            }
        }
    }

    private func color(for level: R1LogEntry.Level) -> Color {
        switch level {
        case .info: return .primary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
