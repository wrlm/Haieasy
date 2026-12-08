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
                    MiniPlayerBar()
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
        let isCurrent = audio.isCurrentItem(item.url)
        let isThisPlaying = isCurrent && audio.isPlaying

        return HStack(spacing: 12) {
            Button {
                audio.togglePlay(item)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isThisPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(isCurrent ? .blue : .accentColor)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name)
                            .font(.body.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            Text(R1Formatters.formatBytes(item.sizeBytes))
                            if item.durationSeconds > 0 {
                                Text("· \(AudioPlayerManager.formatDuration(item.durationSeconds))")
                            }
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
                Label("导出", systemImage: "square.and.arrow.up")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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

struct MiniPlayerBar: View {
    @EnvironmentObject private var audio: AudioPlayerManager

    var body: some View {
        VStack(spacing: 8) {
            Divider()
            VStack(spacing: 6) {
                HStack(spacing: 8) {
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
                    .buttonStyle(.plain)

                    Button {
                        audio.stopPlayback()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("停止播放")
                }

                Slider(
                    value: Binding(
                        get: { min(audio.currentTime, max(0.1, audio.duration)) },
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
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            audio.toggleCurrentPlayback()
                        } label: {
                            Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.title)
                                .foregroundStyle(.blue)
                                .frame(width: 44, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            audio.seek(to: audio.currentTime + 10)
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.title3)
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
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
