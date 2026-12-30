import AppIntents
import SwiftUI

@main
struct MurmurAppMain: App {
    @StateObject private var manager = MurmurSessionManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(manager)
                .onOpenURL { url in
                    if url.host == "start-session" {
                        manager.prepareBackgroundAudioSession()
                        manager.startDictation()
                    }
                }
        }
    }
}

/// Exposes "Start Offline Dictation" to the iPhone Action Button, Lock Screen, and Control Center.
struct QuickDictateIntent: AppIntent {
    static var title: LocalizedStringResource = "Start Murmur Dictation"
    static var description = IntentDescription("Start 100% offline multilingual dictation with Murmur.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        MurmurSessionManager.shared.startDictation()
        return .result()
    }
}

struct ContentView: View {
    @EnvironmentObject var manager: MurmurSessionManager
    @State private var packs: [FfiModelPack] = []
    @State private var downloadingPack: String?

    var body: some View {
        TabView {
            NavigationStack {
                VStack(alignment: .leading, spacing: 18) {
                    Text("100% offline across 75 languages. Enable the Murmur Keyboard (with Allow Full Access) in iOS Settings to dictate in any app.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        Button(manager.state == "listening" ? "Stop Dictation" : "Start Dictation") {
                            if manager.state == "listening" {
                                manager.stopDictation()
                            } else {
                                manager.startDictation()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(manager.state == "listening" ? Color(red: 0.78, green: 0.27, blue: 0.19) : .primary)

                        Text(manager.activeLanguage.uppercased())
                            .font(.caption.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.quaternary, in: Capsule())
                    }

                    Text(manager.previewText.isEmpty ? (manager.lastTranscript.isEmpty ? "Tap Start to test on-device transcription…" : manager.lastTranscript) : manager.previewText)
                        .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
                        .padding(14)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))

                    Spacer()
                }
                .padding()
                .navigationTitle("Murmur")
            }
            .tabItem { Label("Dictate", systemImage: "waveform") }

            NavigationStack {
                List(packs, id: \.id) { pack in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pack.name).font(.headline)
                            Text("\(pack.languages.joined(separator: ", ")) · \(pack.gzBytes / (1024 * 1024)) MB")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if pack.status == "installed" {
                            Text("Ready").font(.caption).foregroundStyle(.green)
                        } else {
                            Button(downloadingPack == pack.id ? "Loading…" : "Download") {
                                downloadingPack = pack.id
                                Task {
                                    await manager.prepareModel(pack.id)
                                    packs = manager.listModels()
                                    downloadingPack = nil
                                }
                            }
                            .disabled(downloadingPack != nil)
                        }
                    }
                }
                .navigationTitle("75 Languages")
                .onAppear { packs = manager.listModels() }
            }
            .tabItem { Label("Languages", systemImage: "globe") }
        }
    }
}
