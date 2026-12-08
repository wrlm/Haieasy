import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var audio: AudioPlayerManager

    @State private var itemToRename: LocalRecordingItem?
    @State private var renameText: String = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let err = audio.playerError {
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }

                List {
                    if audio.localRecordings.isEmpty {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("暂无已保存的本地录音")
                                    .font(.headline)
                                Text("在「录音卡」页签导出录音后，音频会以 MP3 格式直接保存在手机本地，断开蓝牙也可以随时播放、倍速回听或转发到微信/文件 App。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8)
                        }
                    } else {
                        Section {
                            ForEach(audio.localRecordings) { item in
                                recordingRow(item)
                            }
                        } header: {
                            Text("本地已保存 (\(audio.localRecordings.count))")
                        } footer: {
                            Text("录音同样可以在 iPhone 自带的「文件」App →「我的 iPhone」→「R1Note」→「Recordings」中找到。")
                        }
                    }
                }

                if audio.currentPlayingURL != nil {
                    miniPlayerBar
                }
            }
            .navigationTitle("本地录音")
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
                TextField("新文件名（不含后缀）", text: $renameText)
                Button("保存") {
                    if let target = itemToRename {
                        _ = audio.renameLocalRecording(target, newNameWithoutExt: renameText)
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func recordingRow(_ item: LocalRecordingItem) -> some View {
        let isCurrent = (audio.currentPlayingURL == item.url)

        return HStack(spacing: 12) {
            Button {
                audio.togglePlay(item)
            } label: {
                Image(systemName: (isCurrent && audio.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(isCurrent ? .blue : .accentColor)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(R1Formatters.formatBytes(item.sizeBytes))
                    if item.durationSeconds > 0 {
                        Text("· \(AudioPlayerManager.formatDuration(item.durationSeconds))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }

            Spacer()

            ShareLink(item: item.url) {
                Image(systemName: "square.and.arrow.up")
                    .padding(6)
            }
            .buttonStyle(.plain)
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

    private var miniPlayerBar: some View {
        VStack(spacing: 8) {
            Divider()
            VStack(spacing: 6) {
                HStack {
                    Text(audio.currentPlayingURL?.lastPathComponent ?? "")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        audio.cyclePlaybackRate()
                    } label: {
                        Text(String(format: "%.2gx", audio.playbackRate))
                            .font(.caption.monospacedDigit().bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }

                Slider(
                    value: Binding(
                        get: { audio.currentTime },
                        set: { audio.seek(to: $0) }
                    ),
                    in: 0...max(0.1, audio.duration)
                )

                HStack {
                    Text(AudioPlayerManager.formatDuration(audio.currentTime))
                    Spacer()
                    HStack(spacing: 24) {
                        Button {
                            audio.seek(to: audio.currentTime - 10)
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.title3)
                        }

                        Button {
                            if let cur = audio.localRecordings.first(where: { $0.url == audio.currentPlayingURL }) {
                                audio.togglePlay(cur)
                            }
                        } label: {
                            Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                        }

                        Button {
                            audio.seek(to: audio.currentTime + 10)
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.title3)
                        }
                    }
                    Spacer()
                    Text(AudioPlayerManager.formatDuration(audio.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .background(.ultraThinMaterial)
    }
}
