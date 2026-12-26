import AVFoundation
import CoreMedia
import Foundation

struct LocalRecordingItem: Identifiable, Equatable {
    let url: URL
    let name: String
    let sizeBytes: Int64
    let modifiedAt: Date
    var durationSeconds: TimeInterval

    var id: URL { url }
}

@MainActor
final class AudioPlayerManager: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var localRecordings: [LocalRecordingItem] = []
    @Published var currentPlayingURL: URL?
    @Published var isPlaying: Bool = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var playbackRate: Float = 1.0
    @Published var playerError: String?

    private var player: AVAudioPlayer?
    private var progressTimer: Timer?

    override init() {
        super.init()
        reloadRecordings()
    }

    static var recordingsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func normalizedURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func saveRecordingData(_ data: Data, suggestedBaseName: String) throws -> URL {
        let ext = R1Protocol.isLikelyMP3(data) ? "mp3" : "avo"
        let dir = recordingsDirectory
        var target = dir.appendingPathComponent("\(suggestedBaseName).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent("\(suggestedBaseName)_\(suffix).\(ext)")
            suffix += 1
        }
        try data.write(to: target, options: .atomic)
        return normalizedURL(target)
    }

    /// 零内存拷贝保存大文件录音（仅读取首 4 字节判断 MP3 头后直接移动文件）
    static func saveRecordingFile(from tempURL: URL, suggestedBaseName: String) throws -> URL {
        let headData: Data
        if let fh = try? FileHandle(forReadingFrom: tempURL) {
            defer { try? fh.close() }
            headData = (try? fh.read(upToCount: 4)) ?? Data()
        } else {
            headData = Data()
        }
        let ext = R1Protocol.isLikelyMP3(headData) ? "mp3" : "avo"
        let dir = recordingsDirectory
        var target = dir.appendingPathComponent("\(suggestedBaseName).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent("\(suggestedBaseName)_\(suffix).\(ext)")
            suffix += 1
        }
        try FileManager.default.moveItem(at: tempURL, to: target)
        return normalizedURL(target)
    }

    func reloadRecordings() {
        let dir = Self.recordingsDirectory
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            localRecordings = []
            return
        }

        let audioURLs = urls.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "mp3" || ext == "avo" || ext == "m4a" || ext == "wav"
        }

        var items: [LocalRecordingItem] = audioURLs.compactMap { rawURL in
            let url = Self.normalizedURL(rawURL)
            let res = try? url.resourceValues(forKeys: keys)
            let size = Int64(res?.fileSize ?? 0)
            let mod = res?.contentModificationDate ?? Date.distantPast
            return LocalRecordingItem(
                url: url,
                name: url.lastPathComponent,
                sizeBytes: size,
                modifiedAt: mod,
                durationSeconds: 0
            )
        }
        items.sort { $0.modifiedAt > $1.modifiedAt }
        localRecordings = items

        Task { [weak self] in
            guard let self else { return }
            var updated = items
            for idx in updated.indices {
                let asset = AVURLAsset(url: updated[idx].url)
                if let dur = try? await asset.load(.duration) {
                    let secs = dur.seconds
                    if secs.isFinite && secs > 0 {
                        updated[idx].durationSeconds = secs
                    }
                }
            }
            self.localRecordings = updated
        }
    }

    func isCurrentItem(_ url: URL) -> Bool {
        guard let currentPlayingURL else { return false }
        return Self.normalizedURL(currentPlayingURL).path == Self.normalizedURL(url).path
    }

    func localRecording(for remoteFile: R1RemoteFile) -> LocalRecordingItem? {
        let prefix = remoteFile.suggestedFilenameBase
        return localRecordings.first { item in
            let base = item.url.deletingPathExtension().lastPathComponent
            return base == prefix || base.hasPrefix("\(prefix)_")
        }
    }

    func toggleCurrentPlayback() {
        guard let currentURL = currentPlayingURL else { return }
        if let player {
            if isPlaying || player.isPlaying {
                player.pause()
                isPlaying = false
                stopTimer()
            } else {
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playback, mode: .default)
                    try session.setActive(true)
                } catch {
                    playerError = "音频会话激活失败：\(error.localizedDescription)"
                }
                player.enableRate = true
                player.rate = playbackRate
                if player.play() {
                    isPlaying = true
                    startTimer()
                } else {
                    startPlayback(url: currentURL)
                }
            }
        } else {
            startPlayback(url: currentURL)
        }
    }

    func togglePlay(_ item: LocalRecordingItem) {
        togglePlay(url: item.url)
    }

    func togglePlay(url rawURL: URL) {
        let normalized = Self.normalizedURL(rawURL)
        if isCurrentItem(normalized), player != nil {
            toggleCurrentPlayback()
            return
        }
        startPlayback(url: normalized)
    }

    func startPlayback(url rawURL: URL) {
        let url = Self.normalizedURL(rawURL)
        stopPlayback()
        playerError = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)

            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.enableRate = true
            p.rate = playbackRate
            p.prepareToPlay()
            guard p.play() else {
                throw NSError(domain: "Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "音频格式无法直接解码播放"])
            }
            player = p
            currentPlayingURL = url
            duration = p.duration
            currentTime = 0
            isPlaying = true
            startTimer()
        } catch {
            playerError = "播放失败：\(error.localizedDescription)"
        }
    }

    func seek(to seconds: TimeInterval) {
        guard let player else { return }
        player.currentTime = max(0, min(seconds, player.duration))
        currentTime = player.currentTime
    }

    func cyclePlaybackRate() {
        let rates: [Float] = [1.0, 1.25, 1.5, 2.0]
        if let idx = rates.firstIndex(of: playbackRate) {
            playbackRate = rates[(idx + 1) % rates.count]
        } else {
            playbackRate = 1.0
        }
        player?.enableRate = true
        player?.rate = playbackRate
    }

    func stopPlayback() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        currentPlayingURL = nil
    }

    func deleteLocalRecording(_ item: LocalRecordingItem) {
        deleteLocalRecordings([item])
    }

    func deleteLocalRecordings(_ items: [LocalRecordingItem]) {
        guard !items.isEmpty else { return }
        for item in items {
            if isCurrentItem(item.url) {
                stopPlayback()
            }
            try? FileManager.default.removeItem(at: item.url)
            let txtURL = SpeechTranscriptionManager.transcriptURL(for: item.url)
            try? FileManager.default.removeItem(at: txtURL)
        }
        reloadRecordings()
    }

    func renameLocalRecording(_ item: LocalRecordingItem, newNameWithoutExt: String) -> Bool {
        let cleaned = newNameWithoutExt
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        guard !cleaned.isEmpty else { return false }

        let ext = item.url.pathExtension
        let newURL = Self.normalizedURL(item.url.deletingLastPathComponent().appendingPathComponent("\(cleaned).\(ext)"))
        if newURL.path == Self.normalizedURL(item.url).path { return true }
        guard !FileManager.default.fileExists(atPath: newURL.path) else { return false }

        let wasPlaying = isCurrentItem(item.url)
        let savedPos = currentTime
        if wasPlaying { stopPlayback() }

        do {
            try FileManager.default.moveItem(at: item.url, to: newURL)
            let oldTxt = SpeechTranscriptionManager.transcriptURL(for: item.url)
            let newTxt = SpeechTranscriptionManager.transcriptURL(for: newURL)
            if FileManager.default.fileExists(atPath: oldTxt.path) {
                try? FileManager.default.moveItem(at: oldTxt, to: newTxt)
            }
            reloadRecordings()
            if wasPlaying {
                startPlayback(url: newURL)
                seek(to: savedPos)
            }
            return true
        } catch {
            playerError = "重命名失败：\(error.localizedDescription)"
            return false
        }
    }

    private func startTimer() {
        stopTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                self.duration = player.duration
            }
        }
    }

    private func stopTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.currentTime = 0
            self.stopTimer()
        }
    }

    static func formatDuration(_ secs: TimeInterval) -> String {
        guard secs.isFinite && secs > 0 else { return "00:00" }
        let total = Int(secs.rounded())
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}
