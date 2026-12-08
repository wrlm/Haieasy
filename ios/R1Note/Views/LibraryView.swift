import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var audio: AudioPlayerManager

    @State private var itemToRename: LocalRecordingItem?
    @State private var renameText: String = ""
    @State private var searchText: String = ""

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
        let isCurrent = audio.isCurrentItem(item.url)
        let isThisPlaying = isCurrent && audio.isPlaying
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

            Spacer(minLength: 8)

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
