import SwiftUI

@main
struct R1NoteApp: App {
    @StateObject private var ble = R1BluetoothManager()
    @StateObject private var audio = AudioPlayerManager()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(ble)
                .environmentObject(audio)
                .onAppear {
                    ble.onFileSaved = { _ in
                        Task { @MainActor in
                            audio.reloadRecordings()
                        }
                    }
                }
        }
    }
}

struct MainTabView: View {
    @EnvironmentObject private var ble: R1BluetoothManager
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
