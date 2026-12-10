import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @EnvironmentObject private var speech: SpeechTranscriptionManager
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

                Section("语音转写") {
                    NavigationLink {
                        TranscriptionSettingsView()
                    } label: {
                        HStack {
                            Label("转写引擎与云端点", systemImage: "waveform.and.mic")
                            Spacer()
                            Text(speech.currentEngineDisplayName)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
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

// MARK: - 语音转写引擎与远程端点管理

struct TranscriptionSettingsView: View {
    @EnvironmentObject private var speech: SpeechTranscriptionManager
    var showsDoneButton: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var editingProfile: CloudTranscriptionProfile?

    var body: some View {
        Form {
            Section {
                Picker("默认转写方式", selection: $speech.selectedEngineID) {
                    Label("手机本地 (Apple)", systemImage: "iphone")
                        .tag(SpeechTranscriptionManager.localEngineID)
                    ForEach(speech.cloudProfiles) { profile in
                        let suffix = profile.isConfigured ? "" : "（未配置）"
                        Label("\(profile.displayName)\(suffix)", systemImage: "cloud")
                            .tag(profile.id)
                    }
                }
            } header: {
                Text("当前默认引擎")
            } footer: {
                Text("也可以在每次查看录音转写时随时切换「手机本地」或任意已配置的远程端点。")
            }

            Section {
                ForEach(speech.cloudProfiles) { profile in
                    Button {
                        editingProfile = profile
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: profile.isConfigured ? "cloud.fill" : "cloud")
                                .foregroundStyle(profile.isConfigured ? .blue : .secondary)
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(profile.displayName)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if speech.selectedEngineID == profile.id {
                                        Text("当前")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.blue.opacity(0.14), in: Capsule())
                                            .foregroundStyle(.blue)
                                    }
                                }

                                if profile.isConfigured {
                                    let host = URL(string: profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines))?.host ?? profile.endpoint
                                    let modelPart = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
                                    Text(modelPart.isEmpty ? host : "\(host) · \(modelPart)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("点击配置端点与 API Key")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Circle()
                                .fill(profile.isConfigured ? Color.green : Color.secondary.opacity(0.35))
                                .frame(width: 8, height: 8)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        if speech.cloudProfiles.count > 1 {
                            Button(role: .destructive) {
                                speech.deleteProfile(id: profile.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }

                Button {
                    let created = speech.addNewProfile()
                    editingProfile = created
                } label: {
                    Label("添加远程配置", systemImage: "plus.circle")
                }
            } header: {
                Text("远程云转写端点")
            } footer: {
                Text("支持阿里云百炼（Qwen3-ASR）与标准 OpenAI /v1/audio/transcriptions（OpenAI、Groq、硅基流动、自建 Whisper 等），长录音均会自动沿 MP3 帧边界无损分片。")
            }
        }
        .navigationTitle("语音转写配置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .sheet(item: $editingProfile) { target in
            CloudProfileEditorView(profile: target)
                .environmentObject(speech)
        }
    }
}

private struct CloudProfileEditorView: View {
    @EnvironmentObject private var speech: SpeechTranscriptionManager
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var providerType: CloudProviderType
    @State private var endpoint: String
    @State private var apiKey: String
    @State private var model: String
    @State private var showKey: Bool = false

    private let profileID: String

    init(profile: CloudTranscriptionProfile) {
        self.profileID = profile.id
        _name = State(initialValue: profile.name)
        _providerType = State(initialValue: profile.providerType)
        _endpoint = State(initialValue: profile.endpoint)
        _apiKey = State(initialValue: profile.apiKey)
        _model = State(initialValue: profile.model)
    }

    private var draftProfile: CloudTranscriptionProfile {
        CloudTranscriptionProfile(
            id: profileID,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名远程" : name.trimmingCharacters(in: .whitespacesAndNewlines),
            providerType: providerType,
            endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    LabeledContent("配置名称") {
                        TextField("例如：千问 Qwen3-ASR / Groq", text: $name)
                            .multilineTextAlignment(.trailing)
                    }

                    Picker("接口协议", selection: $providerType) {
                        ForEach(CloudProviderType.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    .onChange(of: providerType) { newType in
                        let trimmedEp = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                        let allDefaultEps = CloudProviderType.allCases.map(\.defaultEndpoint)
                        if trimmedEp.isEmpty || allDefaultEps.contains(trimmedEp) {
                            endpoint = newType.defaultEndpoint
                        }
                        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
                        let allDefaultModels = CloudProviderType.allCases.map(\.defaultModel)
                        if trimmedModel.isEmpty || allDefaultModels.contains(trimmedModel) {
                            model = newType.defaultModel
                        }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("接口端点 (Endpoint URL)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(providerType.defaultEndpoint, text: $endpoint)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline, design: .monospaced))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("API Key（局域网自建可留空）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(showKey ? "隐藏" : "显示") {
                                showKey.toggle()
                            }
                            .font(.caption)
                        }
                        Group {
                            if showKey {
                                TextField("sk-...", text: $apiKey)
                            } else {
                                SecureField("sk-...", text: $apiKey)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.subheadline, design: .monospaced))
                    }

                    LabeledContent("模型名") {
                        TextField(providerType.defaultModel, text: $model)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .font(.system(.subheadline, design: .monospaced))
                    }
                } header: {
                    Text("服务端参数")
                } footer: {
                    if providerType == .dashscopeQwenASR {
                        Text("阿里云百炼 Qwen3-ASR 限制单次 3 分钟，App 会自动按 2.5 分钟沿 MP3 帧边界无损分片并实时拼接结果。")
                    } else if providerType == .dashscopeParaformer {
                        Text("通过百炼临时存储直传完整录音，原生支持说话人分离与逐句时间戳（点击文稿时间可直跳播放），单文件支持数小时。")
                    } else {
                        Text("若端点以 /v1 结尾会自动补全 /audio/transcriptions；超过 10 分钟的长录音会自动无损分片上传。")
                    }
                }

                Section {
                    Button {
                        let saved = draftProfile
                        speech.saveProfile(saved)
                        if saved.isConfigured {
                            speech.selectedEngineID = saved.id
                        }
                        dismiss()
                    } label: {
                        Text("保存并设为当前引擎")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!draftProfile.isConfigured)
                }
            }
            .navigationTitle("编辑远程配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        speech.saveProfile(draftProfile)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
