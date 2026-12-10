import SwiftUI
import UIKit

struct LibraryView: View {
    @EnvironmentObject private var audio: AudioPlayerManager
    @EnvironmentObject private var speech: SpeechTranscriptionManager

    @State private var itemToRename: LocalRecordingItem?
    @State private var renameText: String = ""
    @State private var searchText: String = ""
    @State private var itemForTranscript: LocalRecordingItem?

    private var filteredRecordings: [LocalRecordingItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return audio.localRecordings }
        return audio.localRecordings.filter { item in
            let friendly = R1DisplayName.friendlyLocalTitle(from: item.name)
            return item.name.localizedCaseInsensitiveContains(q)
                || friendly.localizedCaseInsensitiveContains(q)
        }
    }

    private var totalBytes: Int64 {
        audio.localRecordings.reduce(0) { $0 + $1.sizeBytes }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let err = audio.playerError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.red.opacity(0.1))
                }

                if audio.localRecordings.isEmpty {
                    emptyStateView
                } else {
                    List {
                        Section {
                            ForEach(filteredRecordings) { item in
                                recordingRow(item)
                            }
                        } header: {
                            Text("共 \(audio.localRecordings.count) 条 · \(R1Formatters.formatBytes(totalBytes))")
                                .textCase(nil)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable {
                        audio.reloadRecordings()
                    }
                }

                if audio.currentPlayingURL != nil {
                    MiniPlayerBar()
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("本地录音")
            .searchable(text: $searchText, prompt: "搜索录音")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        audio.reloadRecordings()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .alert("重命名录音", isPresented: Binding(
                get: { itemToRename != nil },
                set: { if !$0 { itemToRename = nil } }
            )) {
                TextField("输入新名称", text: $renameText)
                Button("保存") {
                    if let target = itemToRename {
                        _ = audio.renameLocalRecording(target, newNameWithoutExt: renameText)
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(item: $itemForTranscript) { target in
                TranscriptSheetView(item: target)
                    .environmentObject(audio)
                    .environmentObject(speech)
                    .presentationDetents([.large, .medium])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "waveform.circle")
                .font(.system(size: 52))
                .foregroundStyle(.secondary.opacity(0.6))
            Text("暂无本地录音")
                .font(.headline)
            Text("在「R1 录音卡」页面导出录音后，即可离线播放或转发。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func recordingRow(_ item: LocalRecordingItem) -> some View {
        let _ = speech.transcriptVersion
        let isCurrent = audio.isCurrentItem(item.url)
        let isThisPlaying = isCurrent && audio.isPlaying
        let hasTxt = speech.hasTranscript(for: item.url)
        let isTranscribingThis = speech.isTranscribing && speech.activeRecordingURL?.path == AudioPlayerManager.normalizedURL(item.url).path
        let displayTitle = R1DisplayName.friendlyLocalTitle(from: item.name)

        return HStack(spacing: 12) {
            Button {
                audio.togglePlay(item)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(isThisPlaying ? Color.orange.opacity(0.16) : (isCurrent ? Color.blue.opacity(0.18) : Color.blue.opacity(0.1)))
                            .frame(width: 38, height: 38)
                        Image(systemName: isThisPlaying ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isThisPlaying ? .orange : .blue)
                            .offset(x: isThisPlaying ? 0 : 1)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayTitle)
                            .font(.body.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            if item.durationSeconds > 0 {
                                Text(AudioPlayerManager.formatDuration(item.durationSeconds))
                                Text("·")
                            }
                            Text(R1Formatters.formatBytes(item.sizeBytes))
                            if isThisPlaying {
                                Text("· 播放中")
                                    .foregroundStyle(.blue)
                            } else if isCurrent {
                                Text("· 已暂停")
                                    .foregroundStyle(.orange)
                            } else if hasTxt {
                                Text("· 已转写")
                                    .foregroundStyle(.teal)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            Spacer(minLength: 6)

            Button {
                itemForTranscript = item
            } label: {
                Group {
                    if isTranscribingThis {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: hasTxt ? "doc.text.fill" : "text.quote")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(hasTxt ? .teal : .indigo)
                    }
                }
                .frame(width: 34, height: 34)
                .background((hasTxt ? Color.teal : Color.indigo).opacity(0.12), in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(hasTxt ? "查看转写文稿" : "语音转文字")

            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.blue)
                    .frame(width: 34, height: 34)
                    .background(Color.blue.opacity(0.1), in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("导出分享")
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button {
                audio.togglePlay(item)
            } label: {
                Label(isThisPlaying ? "暂停" : "播放", systemImage: isThisPlaying ? "pause.fill" : "play.fill")
            }

            Button {
                itemForTranscript = item
            } label: {
                Label(hasTxt ? "查看转写文稿" : "Apple 本地转写", systemImage: "text.quote")
            }

            Button {
                renameText = item.url.deletingPathExtension().lastPathComponent
                itemToRename = item
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            Button(role: .destructive) {
                audio.deleteLocalRecording(item)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                audio.deleteLocalRecording(item)
            } label: {
                Label("删除", systemImage: "trash")
            }

            Button {
                renameText = item.url.deletingPathExtension().lastPathComponent
                itemToRename = item
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.orange)
        }
    }
}

// MARK: - 悬浮毛玻璃播放控制卡片

struct MiniPlayerBar: View {
    @EnvironmentObject private var audio: AudioPlayerManager

    var body: some View {
        let title = R1DisplayName.friendlyLocalTitle(from: audio.currentPlayingURL?.lastPathComponent ?? "")

        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: audio.isPlaying ? "waveform" : "waveform.slash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(audio.isPlaying ? .blue : .secondary)

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                Spacer()

                Button {
                    audio.cyclePlaybackRate()
                } label: {
                    Text(String(format: "%.2gx", audio.playbackRate))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                Button {
                    audio.stopPlayback()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭播放器")
            }

            VStack(spacing: 4) {
                Slider(
                    value: Binding(
                        get: { min(audio.currentTime, max(0.1, audio.duration)) },
                        set: { audio.seek(to: $0) }
                    ),
                    in: 0...max(0.1, audio.duration)
                )
                .tint(.blue)

                HStack {
                    Text(AudioPlayerManager.formatDuration(audio.currentTime))
                    Spacer()
                    Text(AudioPlayerManager.formatDuration(audio.duration))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 34) {
                Button {
                    audio.seek(to: audio.currentTime - 10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    audio.toggleCurrentPlayback()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.blue)
                            .frame(width: 44, height: 44)
                        Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .offset(x: audio.isPlaying ? 0 : 1.5)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    audio.seek(to: audio.currentTime + 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.1), radius: 10, y: 4)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Apple 端侧语音转写详情弹层

private struct TranscriptSheetView: View {
    let item: LocalRecordingItem

    @EnvironmentObject private var audio: AudioPlayerManager
    @EnvironmentObject private var speech: SpeechTranscriptionManager
    @Environment(\.dismiss) private var dismiss

    @State private var copied = false
    @State private var showCloudConfig = false
    @State private var forcePlainText = false

    private struct TranscriptLineItem: Identifiable {
        let id: Int
        let seconds: TimeInterval?
        let timeLabel: String?
        let speaker: String?
        let speakerIndex: Int
        let text: String
    }

    private func parseTimelineLines(from text: String) -> [TranscriptLineItem] {
        let rawLines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var items: [TranscriptLineItem] = []
        for (idx, line) in rawLines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") else {
                continue
            }
            let timeStr = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
            guard let secs = parseTimestampSeconds(timeStr) else { continue }
            var rest = String(trimmed[trimmed.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)
            var speaker: String? = nil
            var speakerIdx = 0
            if let colonRange = rest.range(of: "：") ?? rest.range(of: ":") {
                let candidate = String(rest[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                if candidate.hasPrefix("说话人") || candidate.lowercased().hasPrefix("speaker") {
                    speaker = candidate
                    let digits = candidate.filter(\.isNumber)
                    speakerIdx = max(0, (Int(digits) ?? 1) - 1)
                    rest = String(rest[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
            }
            items.append(TranscriptLineItem(
                id: idx,
                seconds: secs,
                timeLabel: timeStr,
                speaker: speaker,
                speakerIndex: speakerIdx,
                text: rest
            ))
        }
        return items
    }

    private func parseTimestampSeconds(_ s: String) -> TimeInterval? {
        let parts = s.split(separator: ":").compactMap { Int($0) }
        if parts.count == 2 {
            return TimeInterval(parts[0] * 60 + parts[1])
        } else if parts.count == 3 {
            return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        }
        return nil
    }

    private func speakerColor(for index: Int) -> Color {
        let palette: [Color] = [.blue, .teal, .purple, .orange, .pink, .indigo]
        return palette[abs(index) % palette.count]
    }

    private func jumpAndPlay(to seconds: TimeInterval) {
        if !audio.isCurrentItem(item.url) {
            audio.startPlayback(url: item.url)
        }
        audio.seek(to: seconds)
        if !audio.isPlaying {
            audio.toggleCurrentPlayback()
        }
    }

    private var normalizedURL: URL {
        AudioPlayerManager.normalizedURL(item.url)
    }

    private var isTranscribingThis: Bool {
        speech.isTranscribing && speech.activeRecordingURL?.path == normalizedURL.path
    }

    private var savedText: String? {
        let _ = speech.transcriptVersion
        return speech.loadTranscript(for: normalizedURL)
    }

    private var displayedText: String {
        if isTranscribingThis {
            return speech.liveText
        }
        return savedText ?? ""
    }

    var body: some View {
        let isThisPlaying = audio.isCurrentItem(item.url) && audio.isPlaying
        let title = R1DisplayName.friendlyLocalTitle(from: item.name)

        NavigationStack {
            VStack(spacing: 14) {
                // 顶部录音信息 + 伴听播放键 + 语言切换
                HStack(spacing: 12) {
                    Button {
                        audio.togglePlay(item)
                    } label: {
                        ZStack {
                            Circle()
                                .fill(isThisPlaying ? Color.orange.opacity(0.16) : Color.blue.opacity(0.14))
                                .frame(width: 40, height: 40)
                            Image(systemName: isThisPlaying ? "pause.fill" : "play.fill")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(isThisPlaying ? .orange : .blue)
                                .offset(x: isThisPlaying ? 0 : 1)
                        }
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            if item.durationSeconds > 0 {
                                Text(AudioPlayerManager.formatDuration(item.durationSeconds))
                                Text("·")
                            }
                            Text(R1Formatters.formatBytes(item.sizeBytes))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }

                    Spacer()
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                // 转写引擎选择（手机本地 / 远程 A / B / C）+ 语言选择
                HStack(spacing: 10) {
                    Menu {
                        Button {
                            speech.selectedEngineID = SpeechTranscriptionManager.localEngineID
                        } label: {
                            if speech.selectedEngineID == SpeechTranscriptionManager.localEngineID {
                                Label("手机本地 (Apple)", systemImage: "checkmark")
                            } else {
                                Label("手机本地 (Apple)", systemImage: "iphone")
                            }
                        }

                        Divider()

                        ForEach(speech.cloudProfiles) { profile in
                            Button {
                                speech.selectedEngineID = profile.id
                                if !profile.isConfigured {
                                    showCloudConfig = true
                                }
                            } label: {
                                let labelText = profile.isConfigured ? profile.displayName : "\(profile.displayName)（未配置）"
                                if speech.selectedEngineID == profile.id {
                                    Label(labelText, systemImage: "checkmark")
                                } else {
                                    Label(labelText, systemImage: "cloud")
                                }
                            }
                        }

                        Divider()

                        Button {
                            showCloudConfig = true
                        } label: {
                            Label("配置远程端点与 Key...", systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: speech.selectedCloudProfile == nil ? "iphone" : "cloud.fill")
                                .foregroundStyle(speech.selectedCloudProfile == nil ? .indigo : .blue)
                            Text(speech.currentEngineDisplayName)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(isTranscribingThis)

                    Menu {
                        ForEach(TranscriptLanguage.allCases) { lang in
                            Button {
                                speech.selectedLanguage = lang
                            } label: {
                                if speech.selectedLanguage == lang {
                                    Label(lang.label, systemImage: "checkmark")
                                } else {
                                    Text(lang.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "globe")
                                .foregroundStyle(.secondary)
                            Text(speech.selectedLanguage.label)
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(isTranscribingThis)
                }

                if let err = speech.errorMessage, speech.activeRecordingURL?.path == normalizedURL.path {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if isTranscribingThis {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(speech.statusText.isEmpty ? "正在本地转写..." : speech.statusText)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("取消", role: .destructive) {
                            speech.cancel()
                        }
                        .font(.footnote.weight(.medium))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.indigo.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                // 主文稿展示区
                if !displayedText.isEmpty {
                    let timelineItems = parseTimelineLines(from: displayedText)
                    let hasTimeline = !timelineItems.isEmpty

                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label(
                                    speech.lastEngineLabel.isEmpty ? "转写文稿" : "\(speech.lastEngineLabel)",
                                    systemImage: hasTimeline ? "person.2.wave.2.fill" : "sparkles"
                                )
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.teal)
                                Spacer()
                                if hasTimeline {
                                    Button(forcePlainText ? "时间轴视图" : "纯文本") {
                                        forcePlainText.toggle()
                                    }
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                }
                                Text("\(displayedText.count) 字")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Divider()

                            if hasTimeline && !forcePlainText {
                                LazyVStack(alignment: .leading, spacing: 12) {
                                    ForEach(timelineItems) { seg in
                                        let isActive = audio.isCurrentItem(item.url)
                                            && seg.seconds != nil
                                            && audio.currentTime >= (seg.seconds ?? 0)
                                            && {
                                                if let nextSeg = timelineItems.first(where: { $0.id == seg.id + 1 }),
                                                   let nextSec = nextSeg.seconds {
                                                    return audio.currentTime < nextSec
                                                }
                                                return true
                                            }()

                                        VStack(alignment: .leading, spacing: 6) {
                                            HStack(spacing: 8) {
                                                if let spk = seg.speaker {
                                                    Text(spk)
                                                        .font(.caption2.weight(.semibold))
                                                        .padding(.horizontal, 8)
                                                        .padding(.vertical, 3)
                                                        .background(speakerColor(for: seg.speakerIndex).opacity(0.15), in: Capsule())
                                                        .foregroundStyle(speakerColor(for: seg.speakerIndex))
                                                }

                                                if let timeLabel = seg.timeLabel, let secs = seg.seconds {
                                                    Button {
                                                        jumpAndPlay(to: secs)
                                                    } label: {
                                                        HStack(spacing: 3) {
                                                            Image(systemName: "play.fill")
                                                                .font(.system(size: 8))
                                                            Text(timeLabel)
                                                                .font(.caption2.monospacedDigit().weight(.medium))
                                                        }
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 3)
                                                        .background(Color.blue.opacity(isActive ? 0.22 : 0.1), in: Capsule())
                                                        .foregroundStyle(.blue)
                                                    }
                                                    .buttonStyle(.plain)
                                                }

                                                Spacer()
                                            }

                                            Text(seg.text)
                                                .font(.body)
                                                .lineSpacing(5)
                                                .foregroundStyle(.primary)
                                                .textSelection(.enabled)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(10)
                                        .background(
                                            isActive ? Color.blue.opacity(0.08) : Color(.tertiarySystemGroupedBackground).opacity(0.6),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        )
                                        .onTapGesture {
                                            if let secs = seg.seconds {
                                                jumpAndPlay(to: secs)
                                            }
                                        }
                                    }
                                }
                            } else {
                                Text(displayedText)
                                    .font(.body)
                                    .lineSpacing(6)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(16)
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if !isTranscribingThis {
                    VStack(spacing: 14) {
                        Spacer()
                        Image(systemName: speech.selectedCloudProfile == nil ? "text.bubble" : "cloud.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(speech.selectedCloudProfile == nil ? Color.indigo.opacity(0.75) : Color.blue.opacity(0.8))
                        Text(speech.selectedCloudProfile == nil ? "手机端侧语音转文字" : "远程云转写 · \(speech.currentEngineDisplayName)")
                            .font(.headline)
                        Text(speech.selectedCloudProfile == nil
                             ? "使用 Apple 端侧模型免费离线转写，也可在上方切换至远程云转写获取更高精度。"
                             : (speech.selectedCloudProfile?.isConfigured == true
                                ? "将上传音频到「\(speech.currentEngineDisplayName)」进行高精度转写，结果会自动保存为 .txt 文稿。"
                                : "「\(speech.currentEngineDisplayName)」尚未配置端点与 API Key，请点击下方按钮完成配置。"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    Spacer()
                }

                // 底部操作按钮
                if !displayedText.isEmpty && !isTranscribingThis {
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = displayedText
                            copied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copied = false
                            }
                        } label: {
                            Label(copied ? "已复制" : "复制全文", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                .foregroundStyle(.white)
                        }

                        ShareLink(item: displayedText) {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }

                        Button {
                            if let profile = speech.selectedCloudProfile, !profile.isConfigured {
                                showCloudConfig = true
                            } else {
                                speech.transcribe(audioURL: item.url)
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        .accessibilityLabel("使用当前引擎重新转写")
                    }
                } else if !isTranscribingThis {
                    if let profile = speech.selectedCloudProfile, !profile.isConfigured {
                        Button {
                            showCloudConfig = true
                        } label: {
                            Label("配置「\(profile.displayName)」端点与 Key", systemImage: "slider.horizontal.3")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.white)
                        }
                    } else {
                        Button {
                            speech.transcribe(audioURL: item.url)
                        } label: {
                            Label("使用「\(speech.currentEngineDisplayName)」开始转写", systemImage: speech.selectedCloudProfile == nil ? "waveform.and.mic" : "cloud.fill")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(speech.selectedCloudProfile == nil ? Color.indigo : Color.blue, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .foregroundStyle(.white)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("语音转文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showCloudConfig) {
                NavigationStack {
                    TranscriptionSettingsView(showsDoneButton: true)
                        .environmentObject(speech)
                }
            }
        }
    }
}
