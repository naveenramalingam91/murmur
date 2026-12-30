import UIKit

/// Ultra-lightweight (< 20 MiB RAM) iOS Custom Keyboard Extension.
///
/// Loads ZERO ML weights directly — instead communicates with `MurmurApp` over shared App Group
/// state + Darwin Notifications, reading `documentContextBeforeInput` for acoustic context biasing
/// and inserting clean transcripts via `textDocumentProxy.insertText(...)`.
final class MurmurKeyboardViewController: UIInputViewController {
    private let statusLabel = UILabel()
    private let langBadge = UILabel()
    private let micButton = UIButton(type: .system)
    private var isListening = false

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        registerIPC()
        syncFromSharedState()
    }

    deinit {
        MurmurIPC.removeObserver(Unmanaged.passUnretained(self).toOpaque())
    }

    private func buildUI() {
        view.backgroundColor = UIColor(red: 0.965, green: 0.961, blue: 0.945, alpha: 1.0)

        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusLabel.textColor = UIColor(red: 0.38, green: 0.37, blue: 0.35, alpha: 1.0)
        statusLabel.text = "Tap Speak to dictate offline"
        statusLabel.lineBreakMode = .byTruncatingHead

        langBadge.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        langBadge.textColor = UIColor(red: 0.1, green: 0.09, blue: 0.08, alpha: 1.0)
        langBadge.backgroundColor = UIColor(red: 0.91, green: 0.90, blue: 0.87, alpha: 1.0)
        langBadge.layer.cornerRadius = 6
        langBadge.clipsToBounds = true
        langBadge.textAlignment = .center
        langBadge.text = " AUTO "

        let topRow = UIStackView(arrangedSubviews: [statusLabel, langBadge])
        topRow.axis = .horizontal
        topRow.spacing = 8
        topRow.alignment = .center

        let globeBtn = makeIconButton("🌐", action: #selector(handleNextInputMode))
        micButton.setTitle("Speak", for: .normal)
        micButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        micButton.setTitleColor(.white, for: .normal)
        micButton.backgroundColor = UIColor(red: 0.10, green: 0.09, blue: 0.08, alpha: 1.0)
        micButton.layer.cornerRadius = 22
        micButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 28, bottom: 10, right: 28)
        micButton.addTarget(self, action: #selector(handleMicTapped), for: .touchUpInside)

        let backBtn = makeIconButton("⌫", action: #selector(handleBackspace))
        let retBtn = makeIconButton("↵", action: #selector(handleReturn))

        let controls = UIStackView(arrangedSubviews: [globeBtn, micButton, backBtn, retBtn])
        controls.axis = .horizontal
        controls.distribution = .equalSpacing
        controls.alignment = .center

        let stack = UIStackView(arrangedSubviews: [topRow, controls])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
        ])
    }

    private func makeIconButton(_ title: String, action: Selector) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 18)
        btn.setTitleColor(UIColor(red: 0.10, green: 0.09, blue: 0.08, alpha: 1.0), for: .normal)
        btn.addTarget(self, action: action, for: .touchUpInside)
        return btn
    }

    @objc private func handleNextInputMode() {
        advanceToNextInputMode()
    }

    @objc private func handleBackspace() {
        textDocumentProxy.deleteBackward()
    }

    @objc private func handleReturn() {
        textDocumentProxy.insertText("\n")
    }

    @objc private func handleMicTapped() {
        var state = MurmurIPC.readState()
        state.contextBeforeCursor = textDocumentProxy.documentContextBeforeInput
        MurmurIPC.writeState(state)

        if isListening {
            MurmurIPC.post(MurmurIPC.DarwinNotification.cmdStop)
            statusLabel.text = "Polishing…"
            return
        }

        if state.sessionWarm {
            // Continuous warm dictation — zero app switch required!
            MurmurIPC.post(MurmurIPC.DarwinNotification.cmdStart)
        } else if let url = URL(string: "murmur://start-session") {
            // Cold start: open container app briefly to activate background audio + Live Activity.
            openContainerApp(url)
        }
    }

    private func openContainerApp(_ url: URL) {
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                app.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = r.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }

    private func registerIPC() {
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        MurmurIPC.observe(MurmurIPC.DarwinNotification.evtStateUpdated, observer: ptr) { _, obs, _, _, _ in
            guard let obs else { return }
            let vc = Unmanaged<MurmurKeyboardViewController>.fromOpaque(obs).takeUnretainedValue()
            DispatchQueue.main.async { vc.syncFromSharedState() }
        }
        MurmurIPC.observe(MurmurIPC.DarwinNotification.evtTranscriptReady, observer: ptr) { _, obs, _, _, _ in
            guard let obs else { return }
            let vc = Unmanaged<MurmurKeyboardViewController>.fromOpaque(obs).takeUnretainedValue()
            DispatchQueue.main.async { vc.consumePendingInsert() }
        }
    }

    private func syncFromSharedState() {
        let s = MurmurIPC.readState()
        isListening = s.state == "listening"
        langBadge.text = " \(s.language.uppercased()) "
        micButton.setTitle(isListening ? "Stop" : "Speak", for: .normal)
        micButton.backgroundColor = isListening
            ? UIColor(red: 0.78, green: 0.27, blue: 0.19, alpha: 1.0)
            : UIColor(red: 0.10, green: 0.09, blue: 0.08, alpha: 1.0)
        if !s.partialPreview.isEmpty {
            statusLabel.text = s.partialPreview
        } else if isListening {
            statusLabel.text = "Listening offline…"
        } else {
            statusLabel.text = s.sessionWarm ? "Ready (instant mic active)" : "Tap Speak to dictate offline"
        }
        consumePendingInsert()
    }

    private func consumePendingInsert() {
        var s = MurmurIPC.readState()
        guard let text = s.pendingInsertText, !text.isEmpty else { return }
        textDocumentProxy.insertText(text + " ")
        s.pendingInsertText = nil
        MurmurIPC.writeState(s)
    }
}
