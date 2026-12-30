import AVFoundation
import Foundation
import UIKit

/// Container-app audio + offline `tinyasr` coordinator.
///
/// Runs ONLY inside `MurmurApp` (never inside the keyboard extension) so `tinyasr` (~40 MiB)
/// and `tinylid` (~7 MiB) never threaten the ~30–48 MiB iOS Keyboard Extension Jetsam limit.
final class MurmurSessionManager: ObservableObject {
    static let shared = MurmurSessionManager()

    @Published var state: String = "idle"
    @Published var activeLanguage: String = "auto"
    @Published var previewText: String = ""
    @Published var lastTranscript: String = ""
    @Published var audioLevel: Float = 0

    private let audioEngine = AVAudioEngine()
    private var engine: MurmurMobileEngine?
    private var liveSession: FfiLiveSession?
    private var sessionWarm = false

    private init() {
        bootstrapEngine()
        registerDarwinObservers()
    }

    private func bootstrapEngine() {
        guard let root = MurmurIPC.sharedContainerURL
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return }

        let modelsDir = root.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let dbPath = root.appendingPathComponent("murmur.db").path

        engine = try? MurmurMobileEngine(
            cacheDir: modelsDir.path,
            dbPath: dbPath,
            seedDir: Bundle.main.resourceURL?.appendingPathComponent("models").path,
            maxLoadedModels: 1,
            lowCpu: false,
            allowDownload: true
        )
    }

    func prepareBackgroundAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.mixWithOthers, .allowBluetoothHFP, .defaultToSpeaker]
            )
            try session.setActive(true)
            sessionWarm = true
            publishIPC(pendingInsert: nil)
        } catch {
            print("Murmur iOS audio session error: \(error)")
        }
    }

    func startDictation() {
        guard liveSession == nil, let engine else { return }
        prepareBackgroundAudioSession()

        let ipcSnapshot = MurmurIPC.readState()
        let ctx = FfiDictationContext(
            appId: nil,
            windowTitle: nil,
            surroundingText: ipcSnapshot.contextBeforeCursor,
            selectedText: nil,
            rawMode: false
        )

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        let sampleRate = UInt32(hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 16_000)

        let listener = BridgeListener(manager: self)
        guard let session = try? engine.startSession(
            context: ctx,
            sampleRate: sampleRate,
            channels: 1,
            listener: listener
        ) else {
            return
        }
        liveSession = session

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self, let active = self.liveSession, let channelData = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            let chCount = Int(buffer.format.channelCount)
            var mono = [Float](repeating: 0, count: frames)
            if chCount == 1 {
                let src = channelData[0]
                for i in 0..<frames { mono[i] = src[i] }
            } else {
                let scale = 1.0 / Float(chCount)
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<chCount { sum += channelData[c][i] }
                    mono[i] = sum * scale
                }
            }
            try? active.pushF32(samples: mono)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            DispatchQueue.main.async {
                self.state = "listening"
                self.previewText = ""
                self.publishIPC(pendingInsert: nil)
            }
        } catch {
            session.cancel()
            liveSession = nil
        }
    }

    func stopDictation() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        guard let session = liveSession else { return }
        liveSession = nil

        DispatchQueue.main.async {
            self.state = "finalizing"
            self.publishIPC(pendingInsert: nil)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let output = try? session.finish()
            DispatchQueue.main.async {
                self.state = "idle"
                self.audioLevel = 0
                if let text = output?.cleanText, !text.isEmpty {
                    self.lastTranscript = text
                    self.activeLanguage = output?.language ?? self.activeLanguage
                    self.publishIPC(pendingInsert: text)
                    MurmurIPC.post(MurmurIPC.DarwinNotification.evtTranscriptReady)
                } else {
                    self.publishIPC(pendingInsert: nil)
                }
            }
        }
    }

    func cancelDictation() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        liveSession?.cancel()
        liveSession = nil
        DispatchQueue.main.async {
            self.state = "idle"
            self.audioLevel = 0
            self.previewText = ""
            self.publishIPC(pendingInsert: nil)
        }
    }

    func handleMemoryWarning() {
        engine?.unloadModelsFromRam()
    }

    func listModels() -> [FfiModelPack] {
        engine?.listModels() ?? []
    }

    func prepareModel(_ packId: String) async {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                _ = try? self.engine?.prepareModel(packOrLang: packId)
                cont.resume()
            }
        }
    }

    fileprivate func publishIPC(pendingInsert: String?) {
        var cur = MurmurIPC.readState()
        cur.state = state
        cur.sessionWarm = sessionWarm
        cur.language = activeLanguage
        cur.audioLevel = audioLevel
        cur.partialPreview = previewText
        if let pendingInsert {
            cur.pendingInsertText = pendingInsert
        }
        cur.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        MurmurIPC.writeState(cur)
        MurmurIPC.post(MurmurIPC.DarwinNotification.evtStateUpdated)
    }

    private func registerDarwinObservers() {
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        MurmurIPC.observe(MurmurIPC.DarwinNotification.cmdStart, observer: ptr) { _, obs, _, _, _ in
            guard let obs else { return }
            Unmanaged<MurmurSessionManager>.fromOpaque(obs).takeUnretainedValue().startDictation()
        }
        MurmurIPC.observe(MurmurIPC.DarwinNotification.cmdStop, observer: ptr) { _, obs, _, _, _ in
            guard let obs else { return }
            Unmanaged<MurmurSessionManager>.fromOpaque(obs).takeUnretainedValue().stopDictation()
        }
        MurmurIPC.observe(MurmurIPC.DarwinNotification.cmdCancel, observer: ptr) { _, obs, _, _, _ in
            guard let obs else { return }
            Unmanaged<MurmurSessionManager>.fromOpaque(obs).takeUnretainedValue().cancelDictation()
        }
    }

    private final class BridgeListener: FfiDictationListener {
        weak var manager: MurmurSessionManager?
        init(manager: MurmurSessionManager) { self.manager = manager }

        func onState(state: String, language: String?, packId: String?) {
            DispatchQueue.main.async {
                self.manager?.state = state
                if let language { self.manager?.activeLanguage = language }
                self.manager?.publishIPC(pendingInsert: nil)
            }
        }
        func onAudioLevel(normalized: Float, dbfs: Float) {
            DispatchQueue.main.async {
                self.manager?.audioLevel = normalized
                self.manager?.publishIPC(pendingInsert: nil)
            }
        }
        func onPartial(committed: String, open: String, tail: String) {
            let joined = [committed, open, tail].filter { !$0.isEmpty }.joined(separator: " ")
            DispatchQueue.main.async {
                self.manager?.previewText = joined
                self.manager?.publishIPC(pendingInsert: nil)
            }
        }
        func onLanguageSwitched(fromLang: String, toLang: String, confidence: Float) {
            DispatchQueue.main.async {
                self.manager?.activeLanguage = toLang
                self.manager?.publishIPC(pendingInsert: nil)
            }
        }
        func onCompleted(output: FfiDictationOutput) {}
        func onError(message: String) {}
    }
}
