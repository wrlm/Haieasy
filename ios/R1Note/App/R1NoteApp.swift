import SwiftUI

@main
struct R1NoteApp: App {
    @StateObject private var ble = R1BluetoothManager()
    @StateObject private var wifi = R1WifiServerManager()
    @StateObject private var audio = AudioPlayerManager()
    @StateObject private var speech = SpeechTranscriptionManager()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(ble)
                .environmentObject(wifi)
                .environmentObject(audio)
                .environmentObject(speech)
                .onAppear {
                    ble.onFileSaved = { _ in
                        Task { @MainActor in
                            audio.reloadRecordings()
                        }
                    }
                    wifi.onFileSaved = { _ in
                        Task { @MainActor in
                            audio.reloadRecordings()
                        }
                    }
                    wifi.onLog = { msg, level in
                        Task { @MainActor in
                            ble.log(msg, level: level)
                        }
                    }
                }
        }
    }
}

struct MainTabView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
    @EnvironmentObject private var wifi: R1WifiServerManager
    @EnvironmentObject private var audio: AudioPlayerManager

    var body: some View {
        TabView {
            DeviceView()
                .tabItem {
                    Label("录音卡", systemImage: "wave.3.right.circle.fill")
                }

            LibraryView()
                .tabItem {
                    Label("本地录音", systemImage: "folder.fill")
                }
                .badge(audio.localRecordings.isEmpty ? nil : "\(audio.localRecordings.count)")

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
        }
    }
}
