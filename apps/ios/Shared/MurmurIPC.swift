import Foundation

/// Shared App Group IPC channel between the lightweight `MurmurKeyboard` (<20 MiB RAM)
/// and the `MurmurApp` container process that owns `AVAudioEngine` + `tinyasr` + `tinylid`.
public enum MurmurIPC {
    public static let appGroupID = "group.dev.murmur.app"

    public enum DarwinNotification {
        public static let cmdStart = "dev.murmur.cmd.start" as CFString
        public static let cmdStop = "dev.murmur.cmd.stop" as CFString
        public static let cmdCancel = "dev.murmur.cmd.cancel" as CFString
        public static let evtStateUpdated = "dev.murmur.evt.state" as CFString
        public static let evtTranscriptReady = "dev.murmur.evt.ready" as CFString
    }

    public struct SharedState: Codable, Equatable {
        public var state: String          // "idle" | "listening" | "finalizing"
        public var sessionWarm: Bool      // true when background AVAudioSession is active
        public var language: String
        public var audioLevel: Float
        public var partialPreview: String
        public var pendingInsertText: String?
        public var contextBeforeCursor: String?
        public var updatedAtMs: Int64

        public static let idle = SharedState(
            state: "idle",
            sessionWarm: false,
            language: "auto",
            audioLevel: 0,
            partialPreview: "",
            pendingInsertText: nil,
            contextBeforeCursor: nil,
            updatedAtMs: 0
        )
    }

    public static var sharedContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    private static var stateFileURL: URL? {
        sharedContainerURL?.appendingPathComponent("ipc_state.json")
    }

    public static func readState() -> SharedState {
        guard let url = stateFileURL,
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(SharedState.self, from: data)
        else {
            return .idle
        }
        return state
    }

    public static func writeState(_ state: SharedState) {
        guard let url = stateFileURL,
              let data = try? JSONEncoder().encode(state)
        else { return }
        try? data.write(to: url, options: .atomic)
    }

    public static func post(_ name: CFString) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name), nil, nil, true)
    }

    public static func observe(
        _ name: CFString,
        observer: UnsafeRawPointer,
        callback: @escaping CFNotificationCallback
    ) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(center, observer, callback, name, nil, .deliverImmediately)
    }

    public static func removeObserver(_ observer: UnsafeRawPointer) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveEveryObserver(center, observer)
    }
}
