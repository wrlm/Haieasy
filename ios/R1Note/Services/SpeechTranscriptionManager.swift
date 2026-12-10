import AVFoundation
import Foundation
import Speech

enum TranscriptLanguage: String, CaseIterable, Identifiable {
    case auto = "auto"
    case zhCN = "zh-CN"
    case enUS = "en-US"
    case zhHK = "zh-HK"
    case jaJP = "ja-JP"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动检测"
        case .zhCN: return "简体中文"
        case .enUS: return "English"
        case .zhHK: return "粤语"
        case .jaJP: return "日本語"
        }
    }

    var locale: Locale {
        switch self {
        case .auto: return Locale(identifier: "zh-CN")
        default: return Locale(identifier: rawValue)
        }
    }

    /// OpenAI Whisper / DashScope Qwen3-ASR 使用的语言码（auto 返回 nil 表示自动识别）
    var isoCode: String? {
        switch self {
        case .zhCN: return "zh"
        case .zhHK: return "yue"
        case .enUS: return "en"
        case .jaJP: return "ja"
        case .auto: return nil
        }
    }

    var openAIIsoCode: String? {
        switch self {
        case .zhCN, .zhHK: return "zh"
        case .enUS: return "en"
        case .jaJP: return "ja"
        case .auto: return nil
        }
    }
}

enum CloudProviderType: String, CaseIterable, Codable, Identifiable, Hashable {
    case dashscopeQwenASR = "dashscope_qwen_asr"
    case dashscopeParaformer = "dashscope_paraformer"
    case openAIMultipart = "openai_multipart"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dashscopeQwenASR: return "阿里云百炼 (Qwen3-ASR 极速)"
        case .dashscopeParaformer: return "阿里云百炼会议 (说话人+时间戳)"
        case .openAIMultipart: return "OpenAI 兼容 (Whisper)"
        }
    }

    var defaultEndpoint: String {
        switch self {
        case .dashscopeQwenASR:
            return "https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation"
        case .dashscopeParaformer:
            return "https://dashscope.aliyuncs.com/api/v1/services/audio/asr/transcription"
        case .openAIMultipart:
            return "https://api.openai.com/v1/audio/transcriptions"
        }
    }

    var defaultModel: String {
        switch self {
        case .dashscopeQwenASR: return "qwen3-asr-flash"
        case .dashscopeParaformer: return "paraformer-v2"
        case .openAIMultipart: return "whisper-1"
        }
    }

    /// 单片安全时长上限（秒）：Qwen3-ASR 限制 3 分钟，按 150 秒切分；OpenAI/Groq 按 600 秒切分；Paraformer 异步支持数小时无需切片
    var maxChunkDurationSeconds: Double {
        switch self {
        case .dashscopeQwenASR: return 150.0
        case .dashscopeParaformer: return 7200.0
        case .openAIMultipart: return 600.0
        }
    }

    /// 单片安全字节上限
    var maxChunkBytes: Int {
        switch self {
        case .dashscopeQwenASR: return 6 * 1024 * 1024
        case .dashscopeParaformer: return 500 * 1024 * 1024
        case .openAIMultipart: return 10 * 1024 * 1024
        }
    }
}

struct CloudTranscriptionProfile: Identifiable, Codable, Equatable, Hashable {
    let id: String
    var name: String
    var providerType: CloudProviderType
    var endpoint: String
    var apiKey: String
    var model: String

    init(
        id: String,
        name: String,
        providerType: CloudProviderType = .openAIMultipart,
        endpoint: String,
        apiKey: String,
        model: String
    ) {
        self.id = id
        self.name = name
        self.providerType = providerType
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.model = model
    }

    enum CodingKeys: String, CodingKey {
        case id, name, providerType, endpoint, apiKey, model
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        endpoint = try c.decode(String.self, forKey: .endpoint)
        apiKey = try c.decode(String.self, forKey: .apiKey)
        model = try c.decode(String.self, forKey: .model)
        if let pt = try c.decodeIfPresent(CloudProviderType.self, forKey: .providerType) {
            providerType = pt
        } else if endpoint.lowercased().contains("dashscope") || model.lowercased().contains("qwen") {
            providerType = .dashscopeQwenASR
        } else {
            providerType = .openAIMultipart
        }
    }

    var effectiveProviderType: CloudProviderType {
        let ep = endpoint.lowercased()
        if ep.contains("/audio/asr/transcription") || model.lowercased().contains("paraformer") || model.lowercased().contains("fun-asr") {
            return .dashscopeParaformer
        }
        if ep.contains("multimodal-generation") || (ep.contains("dashscope") && !ep.contains("audio/transcriptions")) {
            return .dashscopeQwenASR
        }
        return providerType
    }

    var isConfigured: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未命名远程" : trimmed
    }

    /// 公开仓库默认留空，请在 App 内「设置 -> 语音转写引擎」填写个人 API Key
    static let defaultQwenASRKey = ""

    static var defaultProfiles: [CloudTranscriptionProfile] {
        [
            CloudTranscriptionProfile(
                id: "remote-a",
                name: defaultQwenASRKey.isEmpty ? "远程 A (千问 ASR)" : "千问 Qwen3-ASR",
                providerType: .dashscopeQwenASR,
                endpoint: CloudProviderType.dashscopeQwenASR.defaultEndpoint,
                apiKey: defaultQwenASRKey,
                model: CloudProviderType.dashscopeQwenASR.defaultModel
            ),
            CloudTranscriptionProfile(
                id: "remote-b",
                name: defaultQwenASRKey.isEmpty ? "远程 B (百炼会议)" : "百炼会议 (说话人+时间戳)",
                providerType: .dashscopeParaformer,
                endpoint: CloudProviderType.dashscopeParaformer.defaultEndpoint,
                apiKey: defaultQwenASRKey,
                model: CloudProviderType.dashscopeParaformer.defaultModel
            ),
            CloudTranscriptionProfile(
                id: "remote-c",
                name: "远程 C",
                providerType: .openAIMultipart,
                endpoint: "",
                apiKey: "",
                model: "whisper-1"
            )
        ]
    }
}

// MARK: - 纯 Swift 无损 MP3 帧边界分片器（零重编码，精准支持 R1 MPEG2 16kHz 64kbps 与标准 MP3）

enum MP3AudioChunker {
    struct Chunk {
        let data: Data
        let durationSeconds: Double
    }

    private static let mpeg1L3Bitrates: [Int] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let mpeg2L3Bitrates: [Int] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
    private static let mpeg1SampleRates: [Int] = [44100, 48000, 32000, 0]
    private static let mpeg2SampleRates: [Int] = [22050, 24000, 16000, 0]
    private static let mpeg25SampleRates: [Int] = [11025, 12000, 8000, 0]

    static func splitMP3(_ data: Data, maxDurationSeconds: Double, maxBytes: Int) -> [Chunk] {
        let totalCount = data.count
        guard totalCount > 4 else {
            return [Chunk(data: data, durationSeconds: 0)]
        }

        // 跳过开头的 ID3v2 标签（如果存在）
        var offset = 0
        if totalCount >= 10, data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 {
            let tagSize = (Int(data[6] & 0x7F) << 21)
                | (Int(data[7] & 0x7F) << 14)
                | (Int(data[8] & 0x7F) << 7)
                | Int(data[9] & 0x7F)
            let candidate = 10 + tagSize
            if candidate < totalCount {
                offset = candidate
            }
        }

        var chunks: [Chunk] = []
        var chunkStart = offset
        var chunkDuration: Double = 0
        var parsedAnyFrame = false

        while offset + 4 <= totalCount {
            if let frame = parseFrameHeader(data, at: offset), offset + frame.size <= totalCount {
                parsedAnyFrame = true
                let currentBytes = offset - chunkStart
                if currentBytes > 0 && (chunkDuration + frame.duration > maxDurationSeconds || currentBytes + frame.size > maxBytes) {
                    chunks.append(Chunk(data: data.subdata(in: chunkStart..<offset), durationSeconds: chunkDuration))
                    chunkStart = offset
                    chunkDuration = 0
                }
                offset += frame.size
                chunkDuration += frame.duration
            } else {
                offset += 1
            }
        }

        if !parsedAnyFrame {
            // 非 MP3 格式（如 wav/m4a），整包返回
            return [Chunk(data: data, durationSeconds: 0)]
        }

        if chunkStart < totalCount {
            let tail = data.subdata(in: chunkStart..<totalCount)
            if !tail.isEmpty {
                chunks.append(Chunk(data: tail, durationSeconds: chunkDuration))
            }
        }

        return chunks.isEmpty ? [Chunk(data: data, durationSeconds: 0)] : chunks
    }

    private static func parseFrameHeader(_ data: Data, at offset: Int) -> (size: Int, duration: Double)? {
        let b0 = data[offset]
        let b1 = data[offset + 1]
        guard b0 == 0xFF, (b1 & 0xE0) == 0xE0 else { return nil }

        let versionBits = (b1 >> 3) & 0x03
        let layerBits = (b1 >> 1) & 0x03
        // 仅解析 Layer III (01)，MPEG1 (3) / MPEG2 (2) / MPEG2.5 (0)
        guard layerBits == 1, versionBits != 1 else { return nil }

        let b2 = data[offset + 2]
        let bitrateIdx = Int((b2 >> 4) & 0x0F)
        let sampleRateIdx = Int((b2 >> 2) & 0x03)
        let padding = Int((b2 >> 1) & 0x01)

        let isMPEG1 = (versionBits == 3)
        let bitrateKbps = isMPEG1 ? mpeg1L3Bitrates[bitrateIdx] : mpeg2L3Bitrates[bitrateIdx]
        let sampleRate: Int
        switch versionBits {
        case 3: sampleRate = mpeg1SampleRates[sampleRateIdx]
        case 2: sampleRate = mpeg2SampleRates[sampleRateIdx]
        default: sampleRate = mpeg25SampleRates[sampleRateIdx]
        }

        guard bitrateKbps > 0, sampleRate > 0 else { return nil }

        let coeff = isMPEG1 ? 144 : 72
        let samplesPerFrame = isMPEG1 ? 1152.0 : 576.0
        let frameSize = (coeff * bitrateKbps * 1000) / sampleRate + padding
        guard frameSize >= 24 else { return nil }

        let duration = samplesPerFrame / Double(sampleRate)
        return (frameSize, duration)
    }
}

@MainActor
final class SpeechTranscriptionManager: ObservableObject {
    static let localEngineID = "local_apple"

    @Published var activeRecordingURL: URL?
    @Published var isTranscribing: Bool = false
    @Published var statusText: String = ""
    @Published var liveText: String = ""
    @Published var errorMessage: String?
    @Published var lastEngineLabel: String = ""

    @Published var selectedLanguage: TranscriptLanguage {
        didSet {
            UserDefaults.standard.set(selectedLanguage.rawValue, forKey: Self.langStorageKey)
        }
    }

    @Published var selectedEngineID: String {
        didSet {
            UserDefaults.standard.set(selectedEngineID, forKey: Self.engineStorageKey)
        }
    }

    @Published var cloudProfiles: [CloudTranscriptionProfile] {
        didSet {
            persistCloudProfiles()
        }
    }

    @Published private(set) var transcriptVersion: Int = 0

    private var currentTask: Task<Void, Never>?

    private static let langStorageKey = "r1_transcript_lang"
    private static let engineStorageKey = "r1_transcript_engine_id"
    private static let profilesStorageKey = "r1_transcript_cloud_profiles_v1"

    init() {
        let savedLang = UserDefaults.standard.string(forKey: Self.langStorageKey) ?? TranscriptLanguage.zhCN.rawValue
        self.selectedLanguage = TranscriptLanguage(rawValue: savedLang) ?? .zhCN

        var loadedProfiles: [CloudTranscriptionProfile]
        if let data = UserDefaults.standard.data(forKey: Self.profilesStorageKey),
           let decoded = try? JSONDecoder().decode([CloudTranscriptionProfile].self, from: data),
           !decoded.isEmpty {
            loadedProfiles = decoded
        } else {
            loadedProfiles = CloudTranscriptionProfile.defaultProfiles
        }

        // 若本地个人版本内置了默认千问 Key，且 remote-a 之前为空，自动填入方便开箱即用
        var autoSeededQwen = false
        if !CloudTranscriptionProfile.defaultQwenASRKey.isEmpty {
            if let idx = loadedProfiles.firstIndex(where: { $0.id == "remote-a" }),
               loadedProfiles[idx].apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loadedProfiles[idx] = CloudTranscriptionProfile.defaultProfiles[0]
                autoSeededQwen = true
            }
            if let idxB = loadedProfiles.firstIndex(where: { $0.id == "remote-b" }),
               loadedProfiles[idxB].apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loadedProfiles[idxB] = CloudTranscriptionProfile.defaultProfiles[1]
            }
        }

        self.cloudProfiles = loadedProfiles

        let savedEngine = UserDefaults.standard.string(forKey: Self.engineStorageKey)
        if autoSeededQwen {
            self.selectedEngineID = "remote-a"
        } else if let savedEngine,
           savedEngine == Self.localEngineID || loadedProfiles.contains(where: { $0.id == savedEngine }) {
            // 如果之前一直停留在默认本地且现在首次预置了千问 Key，保留用户手动选择；仅当从未选过时优先用已预置的千问
            self.selectedEngineID = savedEngine
        } else if !CloudTranscriptionProfile.defaultQwenASRKey.isEmpty {
            self.selectedEngineID = "remote-a"
        } else {
            self.selectedEngineID = Self.localEngineID
        }
    }

    var selectedCloudProfile: CloudTranscriptionProfile? {
        guard selectedEngineID != Self.localEngineID else { return nil }
        return cloudProfiles.first(where: { $0.id == selectedEngineID })
    }

    var currentEngineDisplayName: String {
        if let profile = selectedCloudProfile {
            return profile.displayName
        }
        return "手机本地"
    }

    func saveProfile(_ profile: CloudTranscriptionProfile) {
        if let idx = cloudProfiles.firstIndex(where: { $0.id == profile.id }) {
            cloudProfiles[idx] = profile
        } else {
            cloudProfiles.append(profile)
        }
    }

    func addNewProfile() -> CloudTranscriptionProfile {
        let nextIndex = cloudProfiles.count + 1
        let item = CloudTranscriptionProfile(
            id: UUID().uuidString,
            name: "远程 \(nextIndex)",
            providerType: .openAIMultipart,
            endpoint: "",
            apiKey: "",
            model: "whisper-1"
        )
        cloudProfiles.append(item)
        return item
    }

    func deleteProfile(id: String) {
        cloudProfiles.removeAll { $0.id == id }
        if selectedEngineID == id {
            selectedEngineID = Self.localEngineID
        }
    }

    private func persistCloudProfiles() {
        if let data = try? JSONEncoder().encode(cloudProfiles) {
            UserDefaults.standard.set(data, forKey: Self.profilesStorageKey)
        }
    }

    static func transcriptURL(for audioURL: URL) -> URL {
        AudioPlayerManager.normalizedURL(audioURL).deletingPathExtension().appendingPathExtension("txt")
    }

    func hasTranscript(for audioURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: Self.transcriptURL(for: audioURL).path)
    }

    func loadTranscript(for audioURL: URL) -> String? {
        let txtURL = Self.transcriptURL(for: audioURL)
        guard let text = try? String(contentsOf: txtURL, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveTranscript(_ text: String, for audioURL: URL) {
        let txtURL = Self.transcriptURL(for: audioURL)
        try? text.write(to: txtURL, atomically: true, encoding: .utf8)
        transcriptVersion += 1
    }

    func deleteTranscript(for audioURL: URL) {
        let txtURL = Self.transcriptURL(for: audioURL)
        try? FileManager.default.removeItem(at: txtURL)
        transcriptVersion += 1
    }

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
        isTranscribing = false
        statusText = ""
    }

    func transcribe(audioURL rawURL: URL) {
        let audioURL = AudioPlayerManager.normalizedURL(rawURL)
        cancel()

        activeRecordingURL = audioURL
        isTranscribing = true
        errorMessage = nil
        liveText = ""

        let language = selectedLanguage
        let chosenCloud = selectedCloudProfile

        if let profile = chosenCloud {
            guard profile.isConfigured else {
                isTranscribing = false
                errorMessage = "「\(profile.displayName)」尚未配置端点 URL，请先前往配置并保存。"
                return
            }
            statusText = "正在准备音频并连接「\(profile.displayName)」..."
            lastEngineLabel = profile.displayName
        } else {
            statusText = "正在准备苹果端侧语音模型..."
            lastEngineLabel = "Apple 本地"
        }

        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let text: String
                if let profile = chosenCloud {
                    text = try await self.transcribeWithCloudChunked(audioURL: audioURL, profile: profile, language: language)
                } else {
                    text = try await self.runLocalTranscription(audioURL: audioURL, language: language)
                }
                if Task.isCancelled { return }
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty {
                    self.errorMessage = "未识别到清晰人声，请确认录音内容或切换识别语言/引擎后重试。"
                } else {
                    self.liveText = cleaned
                    self.saveTranscript(cleaned, for: audioURL)
                }
            } catch is CancellationError {
                // 用户手动取消
            } catch {
                self.errorMessage = "转写失败：\(error.localizedDescription)"
            }
            self.isTranscribing = false
            self.statusText = ""
            self.currentTask = nil
        }
    }

    // MARK: - 远程云转写（支持自动无损 MP3 分片 + 阿里云百炼 Qwen3-ASR & OpenAI 兼容接口）

    private func transcribeWithCloudChunked(
        audioURL: URL,
        profile: CloudTranscriptionProfile,
        language: TranscriptLanguage
    ) async throws -> String {
        let provider = profile.effectiveProviderType

        // 阿里云百炼会议转写（paraformer-v2 / fun-asr）：整文件直传临时 OSS，原生支持多说话人分离 + 逐句毫秒时间戳
        if provider == .dashscopeParaformer {
            return try await transcribeWithDashScopeParaformer(
                audioURL: audioURL,
                profile: profile,
                language: language
            )
        }

        let rawAudio = try Data(contentsOf: audioURL)
        let ext = audioURL.pathExtension.lowercased()
        let baseName = audioURL.deletingPathExtension().lastPathComponent

        let chunks: [MP3AudioChunker.Chunk]
        if ext == "mp3" || R1Protocol.isLikelyMP3(rawAudio) {
            chunks = MP3AudioChunker.splitMP3(
                rawAudio,
                maxDurationSeconds: provider.maxChunkDurationSeconds,
                maxBytes: provider.maxChunkBytes
            )
        } else {
            chunks = [MP3AudioChunker.Chunk(data: rawAudio, durationSeconds: 0)]
        }

        var parts: [String] = []
        let totalChunks = chunks.count

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            if totalChunks > 1 {
                statusText = "正在转写第 \(index + 1) / \(totalChunks) 段（\(profile.displayName)）..."
            } else {
                statusText = "正在上传至「\(profile.displayName)」转写..."
            }

            let pieceName = totalChunks > 1 ? "\(baseName)_part\(index + 1).\(ext.isEmpty ? "mp3" : ext)" : (audioURL.lastPathComponent.isEmpty ? "recording.mp3" : audioURL.lastPathComponent)
            let pieceText = try await uploadChunkWithRetry(
                chunkData: chunk.data,
                fileName: pieceName,
                fileExtension: ext.isEmpty ? "mp3" : ext,
                profile: profile,
                provider: provider,
                language: language
            )
            let cleaned = pieceText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                parts.append(cleaned)
                liveText = parts.joined(separator: "\n")
            }
        }

        return parts.joined(separator: "\n")
    }

    private func uploadChunkWithRetry(
        chunkData: Data,
        fileName: String,
        fileExtension: String,
        profile: CloudTranscriptionProfile,
        provider: CloudProviderType,
        language: TranscriptLanguage
    ) async throws -> String {
        var lastError: Error?
        for attempt in 1...2 {
            try Task.checkCancellation()
            do {
                switch provider {
                case .dashscopeQwenASR:
                    return try await uploadChunkToDashScope(
                        chunkData: chunkData,
                        fileExtension: fileExtension,
                        profile: profile,
                        language: language
                    )
                case .dashscopeParaformer:
                    throw NSError(domain: "R1CloudSpeech", code: 500, userInfo: [NSLocalizedDescriptionKey: "请使用异步文件转写路径"])
                case .openAIMultipart:
                    return try await uploadChunkToOpenAIMultipart(
                        chunkData: chunkData,
                        fileName: fileName,
                        fileExtension: fileExtension,
                        profile: profile,
                        language: language
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                // 4xx 鉴权/参数错误直接抛出不重试
                let code = (error as NSError).code
                if (400...499).contains(code) || attempt == 2 {
                    throw error
                }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
        throw lastError ?? NSError(domain: "R1CloudSpeech", code: -1, userInfo: [NSLocalizedDescriptionKey: "未知网络错误"])
    }

    // MARK: - 阿里云百炼异步文件转写（paraformer-v2 / fun-asr：临时 OSS 直传 + 说话人分离 + 逐句时间戳）

    private func transcribeWithDashScopeParaformer(
        audioURL: URL,
        profile: CloudTranscriptionProfile,
        language: TranscriptLanguage
    ) async throws -> String {
        let key = profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "R1CloudSpeech", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先填写百炼 API Key"])
        }
        let authHeader = key.lowercased().hasPrefix("bearer ") ? key : "Bearer \(key)"
        let modelName = profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "paraformer-v2"
            : profile.model.trimmingCharacters(in: .whitespacesAndNewlines)

        // Step 1: 获取百炼临时 OSS 上传凭证（免费、48 小时自动过期）
        statusText = "正在申请百炼临时上传凭证..."
        let encodedModel = modelName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? modelName
        guard let policyURL = URL(string: "https://dashscope.aliyuncs.com/api/v1/uploads?action=getPolicy&model=\(encodedModel)") else {
            throw NSError(domain: "R1CloudSpeech", code: 400, userInfo: [NSLocalizedDescriptionKey: "上传凭证接口地址无效"])
        }
        var policyReq = URLRequest(url: policyURL)
        policyReq.httpMethod = "GET"
        policyReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
        policyReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        policyReq.timeoutInterval = 30

        let (policyData, policyResp) = try await URLSession.shared.data(for: policyReq)
        try Task.checkCancellation()
        guard let policyHTTP = policyResp as? HTTPURLResponse, (200...299).contains(policyHTTP.statusCode) else {
            let detail = extractErrorMessage(from: policyData) ?? "获取上传凭证失败"
            throw NSError(domain: "R1CloudSpeech", code: (policyResp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [NSLocalizedDescriptionKey: detail])
        }
        guard let policyJSON = (try? JSONSerialization.jsonObject(with: policyData)) as? [String: Any],
              let d = policyJSON["data"] as? [String: Any],
              let uploadHost = d["upload_host"] as? String,
              let uploadDir = d["upload_dir"] as? String,
              let accessKeyId = d["oss_access_key_id"] as? String,
              let signature = d["signature"] as? String,
              let policy = d["policy"] as? String,
              let acl = d["x_oss_object_acl"] as? String,
              let forbidOverwrite = d["x_oss_forbid_overwrite"] as? String,
              let uploadURL = URL(string: uploadHost) else {
            throw NSError(domain: "R1CloudSpeech", code: 500, userInfo: [NSLocalizedDescriptionKey: "解析百炼上传凭证失败"])
        }

        // Step 2: 直传 MP3 到百炼临时 OSS
        let audioData = try Data(contentsOf: audioURL)
        let ext = audioURL.pathExtension.isEmpty ? "mp3" : audioURL.pathExtension.lowercased()
        let remoteFileName = "r1_\(UUID().uuidString.prefix(8)).\(ext)"
        let ossKey = "\(uploadDir)/\(remoteFileName)"
        statusText = "正在上传音频 (\(R1Formatters.formatBytes(Int64(audioData.count))))..."

        let boundary = "Boundary-\(UUID().uuidString)"
        var formBody = Data()
        func addFormField(_ k: String, _ v: String) {
            formBody.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        addFormField("OSSAccessKeyId", accessKeyId)
        addFormField("Signature", signature)
        addFormField("policy", policy)
        addFormField("x-oss-object-acl", acl)
        addFormField("x-oss-forbid-overwrite", forbidOverwrite)
        addFormField("key", ossKey)
        addFormField("success_action_status", "200")
        formBody.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(remoteFileName)\"\r\nContent-Type: audio/mpeg\r\n\r\n".utf8))
        formBody.append(audioData)
        formBody.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var uploadReq = URLRequest(url: uploadURL)
        uploadReq.httpMethod = "POST"
        uploadReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        uploadReq.timeoutInterval = 240

        let (upData, upResp) = try await performUpload(request: uploadReq, body: formBody)
        try Task.checkCancellation()
        guard let upHTTP = upResp as? HTTPURLResponse, (200...299).contains(upHTTP.statusCode) else {
            let detail = extractErrorMessage(from: upData) ?? "临时 OSS 上传失败"
            throw NSError(domain: "R1CloudSpeech", code: (upResp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [NSLocalizedDescriptionKey: detail])
        }

        // Step 3: 提交 paraformer-v2 异步转写任务（开启说话人分离）
        statusText = "已上传，正在提交会议转写任务（说话人分离）..."
        let epStr = profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let submitURL = URL(string: epStr.isEmpty ? CloudProviderType.dashscopeParaformer.defaultEndpoint : epStr) else {
            throw NSError(domain: "R1CloudSpeech", code: 400, userInfo: [NSLocalizedDescriptionKey: "转写任务接口地址无效"])
        }

        let hints: [String]
        switch language {
        case .auto: hints = ["zh", "en"]
        case .zhCN: hints = ["zh", "en"]
        case .zhHK: hints = ["yue", "zh"]
        case .enUS: hints = ["en", "zh"]
        case .jaJP: hints = ["ja", "zh"]
        }

        let submitPayload: [String: Any] = [
            "model": modelName,
            "input": ["file_urls": ["oss://\(ossKey)"]],
            "parameters": [
                "diarization_enabled": true,
                "language_hints": hints
            ]
        ]
        let submitBody = try JSONSerialization.data(withJSONObject: submitPayload, options: [])
        var submitReq = URLRequest(url: submitURL)
        submitReq.httpMethod = "POST"
        submitReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
        submitReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        submitReq.setValue("enable", forHTTPHeaderField: "X-DashScope-Async")
        submitReq.setValue("enable", forHTTPHeaderField: "X-DashScope-OssResourceResolve")
        submitReq.timeoutInterval = 30

        let (subData, subResp) = try await performUpload(request: submitReq, body: submitBody)
        try Task.checkCancellation()
        guard let subHTTP = subResp as? HTTPURLResponse, (200...299).contains(subHTTP.statusCode) else {
            let detail = extractErrorMessage(from: subData) ?? "提交转写任务失败"
            throw NSError(domain: "R1CloudSpeech", code: (subResp as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [NSLocalizedDescriptionKey: detail])
        }
        guard let subJSON = (try? JSONSerialization.jsonObject(with: subData)) as? [String: Any],
              let output = subJSON["output"] as? [String: Any],
              let taskID = output["task_id"] as? String else {
            throw NSError(domain: "R1CloudSpeech", code: 500, userInfo: [NSLocalizedDescriptionKey: "未返回有效 task_id"])
        }

        // Step 4: 轮询任务状态并下载带说话人+时间戳的结构化结果
        guard let taskURL = URL(string: "https://dashscope.aliyuncs.com/api/v1/tasks/\(taskID)") else {
            throw NSError(domain: "R1CloudSpeech", code: 500, userInfo: [NSLocalizedDescriptionKey: "无效的任务查询 URL"])
        }
        let startedAt = Date()
        for _ in 0..<240 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let elapsed = Int(Date().timeIntervalSince(startedAt))
            statusText = "正在云端识别说话人与时间戳（已耗时 \(elapsed)s）..."

            var pollReq = URLRequest(url: taskURL)
            pollReq.httpMethod = "GET"
            pollReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
            pollReq.timeoutInterval = 20

            let (pollData, _) = try await URLSession.shared.data(for: pollReq)
            guard let pollJSON = (try? JSONSerialization.jsonObject(with: pollData)) as? [String: Any],
                  let pollOut = pollJSON["output"] as? [String: Any],
                  let taskStatus = pollOut["task_status"] as? String else {
                continue
            }

            if taskStatus == "SUCCEEDED" {
                guard let results = pollOut["results"] as? [[String: Any]],
                      let first = results.first,
                      let transURLStr = first["transcription_url"] as? String,
                      let transURL = URL(string: transURLStr) else {
                    let subMsg = (pollOut["results"] as? [[String: Any]])?.first?["message"] as? String
                    throw NSError(domain: "R1CloudSpeech", code: 500, userInfo: [NSLocalizedDescriptionKey: subMsg ?? "转写成功但未返回结果链接"])
                }
                statusText = "正在拉取转写文稿..."
                let (resultData, _) = try await URLSession.shared.data(from: transURL)
                return formatParaformerResult(from: resultData)
            } else if taskStatus == "FAILED" || taskStatus == "CANCELED" {
                let errMsg = (pollOut["message"] as? String)
                    ?? ((pollOut["results"] as? [[String: Any]])?.first?["message"] as? String)
                    ?? "云端转写任务失败 (\(taskStatus))"
                throw NSError(domain: "R1CloudSpeech", code: 500, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }
        }
        throw NSError(domain: "R1CloudSpeech", code: 504, userInfo: [NSLocalizedDescriptionKey: "等待云端转写超时"])
    }

    private func formatParaformerResult(from data: Data) -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let transcripts = root["transcripts"] as? [[String: Any]] else {
            return String(data: data, encoding: .utf8) ?? ""
        }

        var lines: [String] = []
        for tr in transcripts {
            if let sentences = tr["sentences"] as? [[String: Any]], !sentences.isEmpty {
                for s in sentences {
                    let rawText = (s["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !rawText.isEmpty else { continue }
                    let beginMs = (s["begin_time"] as? NSNumber)?.doubleValue ?? 0
                    let ts = Self.formatTimestamp(seconds: beginMs / 1000.0)
                    if let spkNum = s["speaker_id"] as? NSNumber {
                        lines.append("[\(ts)] 说话人 \(spkNum.intValue + 1)：\(rawText)")
                    } else {
                        lines.append("[\(ts)] \(rawText)")
                    }
                }
            } else if let fullText = (tr["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !fullText.isEmpty {
                lines.append(fullText)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func formatTimestamp(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func uploadChunkToDashScope(
        chunkData: Data,
        fileExtension: String,
        profile: CloudTranscriptionProfile,
        language: TranscriptLanguage
    ) async throws -> String {
        let epStr = profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: epStr), let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https") else {
            throw NSError(domain: "R1CloudSpeech", code: 400, userInfo: [NSLocalizedDescriptionKey: "百炼端点 URL 格式无效"])
        }

        let mimeSub: String
        switch fileExtension.lowercased() {
        case "wav": mimeSub = "wav"
        case "m4a": mimeSub = "mp4"
        default: mimeSub = "mp3"
        }
        let dataURI = "data:audio/\(mimeSub);base64,\(chunkData.base64EncodedString())"

        let modelName = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
        var asrOptions: [String: Any] = ["enable_itn": true]
        if let langCode = language.isoCode {
            asrOptions["language"] = langCode
        }

        let payload: [String: Any] = [
            "model": modelName.isEmpty ? "qwen3-asr-flash" : modelName,
            "input": [
                "messages": [
                    ["role": "system", "content": [["text": ""]]],
                    ["role": "user", "content": [["audio": dataURI]]]
                ]
            ],
            "parameters": [
                "result_format": "message",
                "asr_options": asrOptions
            ]
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            let authValue = key.lowercased().hasPrefix("bearer ") ? key : "Bearer \(key)"
            req.setValue(authValue, forHTTPHeaderField: "Authorization")
        }
        req.timeoutInterval = 180

        let (respData, response) = try await performUpload(request: req, body: jsonData)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "R1CloudSpeech", code: 2, userInfo: [NSLocalizedDescriptionKey: "未收到有效 HTTP 响应"])
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = extractErrorMessage(from: respData) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "R1CloudSpeech", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "百炼返回 \(http.statusCode)：\(detail)"])
        }

        if let text = extractDashScopeText(from: respData) {
            return text
        }
        throw NSError(domain: "R1CloudSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "未能从百炼响应解析出转写文本"])
    }

    private func extractDashScopeText(from data: Data) -> String? {
        guard let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
              let output = dict["output"] as? [String: Any],
              let choices = output["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            return extractTranscriptText(from: data)
        }

        if let contentArr = message["content"] as? [[String: Any]] {
            let joined = contentArr.compactMap { $0["text"] as? String }.joined()
            return joined
        }
        if let contentStr = message["content"] as? String {
            return contentStr
        }
        return ""
    }

    private func resolvedOpenAIEndpointURL(from rawEndpoint: String) throws -> URL {
        var str = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while str.hasSuffix("/") {
            str.removeLast()
        }
        if str.lowercased().hasSuffix("/v1") {
            str += "/audio/transcriptions"
        }
        guard let url = URL(string: str), let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https") else {
            throw NSError(domain: "R1CloudSpeech", code: 400, userInfo: [NSLocalizedDescriptionKey: "端点 URL 格式无效，请填写 http:// 或 https:// 开头地址"])
        }
        return url
    }

    private func uploadChunkToOpenAIMultipart(
        chunkData: Data,
        fileName: String,
        fileExtension: String,
        profile: CloudTranscriptionProfile,
        language: TranscriptLanguage
    ) async throws -> String {
        let url = try resolvedOpenAIEndpointURL(from: profile.endpoint)
        let mimeType = fileExtension.lowercased() == "wav" ? "audio/wav" : "audio/mpeg"

        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        let modelName = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !modelName.isEmpty {
            appendField(name: "model", value: modelName)
        }
        if let iso = language.openAIIsoCode {
            appendField(name: "language", value: iso)
        }
        appendField(name: "response_format", value: "json")

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(chunkData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/plain;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        let key = profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            let authValue = key.lowercased().hasPrefix("bearer ") ? key : "Bearer \(key)"
            req.setValue(authValue, forHTTPHeaderField: "Authorization")
        }
        req.timeoutInterval = 240

        let (respData, response) = try await performUpload(request: req, body: body)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "R1CloudSpeech", code: 2, userInfo: [NSLocalizedDescriptionKey: "未收到有效 HTTP 响应"])
        }
        guard (200...299).contains(http.statusCode) else {
            let detail = extractErrorMessage(from: respData) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "R1CloudSpeech", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "服务端返回 \(http.statusCode)：\(detail)"])
        }

        if let parsed = extractTranscriptText(from: respData) {
            return parsed
        }
        let rawText = String(data: respData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawText.isEmpty {
            return rawText
        }
        throw NSError(domain: "R1CloudSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "接口返回为空或无法解析"])
    }

    private func performUpload(request: URLRequest, body: Data) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 240
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.upload(for: request, from: body)
    }

    private func extractTranscriptText(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return nil
        }
        if let dict = obj as? [String: Any] {
            for key in ["text", "transcript", "result", "content"] {
                if let s = dict[key] as? String {
                    return s
                }
            }
            if let nested = dict["data"] as? [String: Any] {
                for key in ["text", "transcript", "result", "content"] {
                    if let s = nested[key] as? String {
                        return s
                    }
                }
            }
            if let segments = dict["segments"] as? [[String: Any]] {
                let joined = segments.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !joined.isEmpty { return joined }
            }
        } else if let str = obj as? String {
            return str
        }
        return nil
    }

    private func extractErrorMessage(from data: Data) -> String? {
        if let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] {
            if let err = dict["error"] as? [String: Any], let msg = err["message"] as? String {
                return msg
            }
            if let msg = dict["error"] as? String { return msg }
            if let msg = dict["message"] as? String { return msg }
            if let msg = dict["detail"] as? String { return msg }
            if let code = dict["code"] as? String { return code }
        }
        if let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return String(s.prefix(160))
        }
        return nil
    }

    // MARK: - 手机本地转写（iOS 26/27 SpeechAnalyzer + iOS 16~25 SFSpeechRecognizer）

    private func runLocalTranscription(audioURL: URL, language: TranscriptLanguage) async throws -> String {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            do {
                return try await transcribeWithSpeechAnalyzer(audioURL: audioURL, locale: language.locale)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                statusText = "正在切换到系统语音识别引擎..."
                return try await transcribeWithLegacyRecognizer(audioURL: audioURL, locale: language.locale)
            }
        }
        #endif
        return try await transcribeWithLegacyRecognizer(audioURL: audioURL, locale: language.locale)
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func transcribeWithSpeechAnalyzer(audioURL: URL, locale: Locale) async throws -> String {
        guard SpeechTranscriber.isAvailable else {
            throw NSError(domain: "R1Speech", code: 10, userInfo: [NSLocalizedDescriptionKey: "当前设备不支持端侧 SpeechTranscriber"])
        }

        let resolvedLocale: Locale
        if let eq = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            resolvedLocale = eq
        } else if let fallback = await SpeechTranscriber.supportedLocales.first(where: {
            $0.language.languageCode == locale.language.languageCode
        }) {
            resolvedLocale = fallback
        } else {
            throw NSError(domain: "R1Speech", code: 11, userInfo: [NSLocalizedDescriptionKey: "SpeechTranscriber 暂不支持该语言"])
        }

        let transcriber = SpeechTranscriber(locale: resolvedLocale, preset: .transcription)

        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .unsupported {
            throw NSError(domain: "R1Speech", code: 12, userInfo: [NSLocalizedDescriptionKey: "当前系统不支持下载该语言端侧模型"])
        }

        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(where: { $0.identifier == resolvedLocale.identifier }) {
            _ = try? await AssetInventory.reserve(locale: resolvedLocale)
        }

        if status != .installed {
            statusText = "首次使用，正在下载 Apple 端侧语音模型..."
            if let installRequest = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await installRequest.downloadAndInstall()
            }
        }

        try Task.checkCancellation()
        statusText = "正在本地转写（Apple 端侧引擎）..."

        let audioFile = try AVAudioFile(forReading: audioURL)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collectorTask = Task<String, Error> {
            var finalizedSegments: [String] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isFinal {
                    if !piece.isEmpty {
                        finalizedSegments.append(piece)
                        let snapshot = finalizedSegments.joined(separator: "\n")
                        await MainActor.run {
                            self.liveText = snapshot
                        }
                    }
                } else if !piece.isEmpty {
                    let preview = (finalizedSegments + [piece]).joined(separator: "\n")
                    await MainActor.run {
                        self.liveText = preview
                    }
                }
            }
            return finalizedSegments.joined(separator: "\n")
        }

        do {
            if let lastTime = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastTime)
            } else {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            }
        } catch {
            collectorTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        return try await collectorTask.value
    }
    #endif

    private func requestLegacyAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    private func transcribeWithLegacyRecognizer(audioURL: URL, locale: Locale) async throws -> String {
        let auth = await requestLegacyAuthorization()
        guard auth == .authorized else {
            throw NSError(
                domain: "R1Speech",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "未授予「语音识别」权限，请前往系统设置开启"]
            )
        }

        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw NSError(
                domain: "R1Speech",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "当前语言的苹果语音识别服务暂不可用"]
            )
        }

        statusText = recognizer.supportsOnDeviceRecognition ? "正在本地转写..." : "正在使用苹果语音识别转写..."

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            var latestText = ""
            let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                if let result {
                    let text = result.bestTranscription.formattedString
                    latestText = text
                    Task { @MainActor [weak self] in
                        self?.liveText = text
                    }
                    if result.isFinal && !resumed {
                        resumed = true
                        cont.resume(returning: text)
                    }
                }
                if let error, !resumed {
                    resumed = true
                    if !latestText.isEmpty {
                        cont.resume(returning: latestText)
                    } else {
                        cont.resume(throwing: error)
                    }
                }
            }
            if Task.isCancelled {
                task.cancel()
            }
        }
    }
}
