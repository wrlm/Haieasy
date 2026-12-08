import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @State private var showUnbindAlert = false

    var body: some View {
        NavigationStack {
            Form {
                if ble.isReady {
                    Section("已连接设备") {
                        if let ssn = ble.ssnInfo {
                            LabeledContent("固件版本") {
                                Text("\(ssn.versionFlag)\(ssn.firmwareVersion)")
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Toggle(isOn: Binding(
                            get: { ble.usbStatus?.isEnabled ?? false },
                            set: { newVal in
                                Task { await ble.setUSBMode(newVal) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("U 盘模式")
                                Text("连接电脑拷贝文件用，开启时无法录音")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(ble.downloadingSessionId != nil)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本地绑定凭证 (Token)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("输入 raw_token", text: $ble.rawToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                    }

                    Toggle("直接使用 16 字节原始凭证", isOn: $ble.useDirectTokenBytes)

                    Button("恢复默认凭证") {
                        ble.rawToken = R1Constants.defaultRawToken
                        ble.useDirectTokenBytes = false
                    }
                } header: {
                    Text("设备鉴权")
                } footer: {
                    Text("手机与电脑端使用相同 Token 时可直接互通连接，无需解绑。")
                }

                Section("蓝牙与文件") {
                    Toggle("扫描附近全部蓝牙设备", isOn: $ble.scanAllDevices)

                    if !ble.savedPeripheralID.isEmpty {
                        Button("忘记上次连接的录音卡") {
                            ble.savedPeripheralID = ""
                        }
                    }

                    LabeledContent("文件存储位置") {
                        Text("文件 → R1Note → Recordings")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("诊断与维护") {
                    NavigationLink {
                        CommunicationLogsView()
                    } label: {
                        HStack {
                            Label("通信日志", systemImage: "doc.text.magnifyingglass")
                            Spacer()
                            if !ble.logs.isEmpty {
                                Text("\(ble.logs.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button(role: .destructive) {
                        showUnbindAlert = true
                    } label: {
                        Label("强制解绑设备 (UNBIND)", systemImage: "exclamationmark.triangle")
                    }
                }
            }
            .navigationTitle("设置")
            .alert("确定要发送强制解绑 (UNBIND)？", isPresented: $showUnbindAlert) {
                Button("确认解绑", role: .destructive) {
                    Task { await ble.manualForceUnbind() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅当设备被未知 Token 锁死时使用。发送后蓝牙会立即断开，且固件可能会清除卡内原有录音。")
            }
        }
    }
}

private struct CommunicationLogsView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @State private var copiedLogs = false

    var body: some View {
        Group {
            if ble.logs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("暂无通信日志")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
            } else {
                List {
                    ForEach(ble.logs.reversed()) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.time)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(entry.message)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(for: entry.level))
                                .textSelection(.enabled)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("通信日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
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

                    Button("清空", role: .destructive) {
                        ble.clearLogs()
                    }
                }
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
