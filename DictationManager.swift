import ApplicationServices
import AVFoundation
import Cocoa

/// User-selectable dictation options, persisted in UserDefaults.
enum DictationSettings {
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("auto", "Auto-detect"), ("es", "Spanish"), ("fr", "French"),
        ("de", "German"), ("it", "Italian"), ("pt", "Portuguese"), ("nl", "Dutch"),
        ("ja", "Japanese"), ("zh", "Chinese"), ("ko", "Korean"), ("ru", "Russian"),
        ("hi", "Hindi"), ("ar", "Arabic"),
    ]
    static let modelsDirectory = NSHomeDirectory() + "/.whisper/models"
    private static let languageKey = "SwitchboardDictationLanguage"
    private static let modelKey = "SwitchboardDictationModel"
    private static let defaultModel = "ggml-small.bin"

    static var language: String {
        get {
            let saved = UserDefaults.standard.string(forKey: languageKey) ?? "en"
            return languages.contains { $0.code == saved } ? saved : "en"
        }
        set { UserDefaults.standard.set(newValue, forKey: languageKey) }
    }

    static var modelName: String {
        get {
            // lastPathComponent keeps a hand-edited default inside the models folder.
            let saved = (UserDefaults.standard.string(forKey: modelKey) as NSString?)?.lastPathComponent
            return (saved?.isEmpty == false ? saved : nil) ?? defaultModel
        }
        set { UserDefaults.standard.set(newValue, forKey: modelKey) }
    }

    static var modelPath: String { modelsDirectory + "/" + modelName }

    /// ggml model files present in ~/.whisper/models.
    static func installedModels() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: modelsDirectory)) ?? []
        return files.filter { $0.hasPrefix("ggml-") && $0.hasSuffix(".bin") }.sorted()
    }
}

// ponytail: one model, whisper-cli subprocess — add parakeet/moonshine when a second engine is worth owning
final class DictationManager: NSObject {
    static let minHoldDuration: TimeInterval = 0.3

    private var modelPath: String { DictationSettings.modelPath }

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var startedAt: Date?
    private var overlay = DictationOverlay()
    private var transcription: TranscriptionJob?

    private(set) var isRecording = false
    private(set) var isTranscribing = false

    var setupIssue: (detail: String, tooltip: String)? {
        if SwitchboardTools.findExecutable("whisper-cli") == nil {
            return (
                detail: "Setup: brew install whisper-cpp",
                tooltip: "whisper-cli not found in /opt/homebrew/bin or /usr/local/bin"
            )
        }
        if !FileManager.default.fileExists(atPath: modelPath) {
            return (
                detail: "Setup: add \(DictationSettings.modelName) to ~/.whisper/models",
                tooltip: "Download from huggingface.co/ggerganov/whisper.cpp"
            )
        }
        return nil
    }

    func spaceDown() {
        guard !isRecording, !isTranscribing else { return }
        guard SwitchboardTools.findExecutable("whisper-cli") != nil else {
            overlay.flash("Install whisper-cli")
            return
        }
        guard FileManager.default.fileExists(atPath: modelPath) else {
            overlay.flash("Model not found")
            return
        }
        startRecording()
    }

    func spaceUp() {
        guard isRecording else { return }
        stopRecordingAndTranscribe()
    }

    func optionReleased() {
        if isRecording { stopRecordingAndTranscribe() }
    }

    func cancelIfNeeded() {
        recorder?.stop()
        recorder = nil
        // The job deletes its own audio file when its subprocess exits.
        transcription?.cancel()
        transcription = nil
        isRecording = false
        isTranscribing = false
        overlay.hide()
        cleanupRecordingFile()
    }

    private func startRecording() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("switchboard-dict-\(UUID().uuidString).wav")
        recordingURL = url

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]

        do {
            recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder?.prepareToRecord()
            guard recorder?.record() == true else {
                overlay.flash("Microphone unavailable")
                cleanupRecordingFile()
                return
            }
            startedAt = Date()
            isRecording = true
            overlay.showListening()
        } catch {
            overlay.flash("Microphone permission required")
            cleanupRecordingFile()
        }
    }

    private func stopRecordingAndTranscribe() {
        let duration = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        recorder?.stop()
        recorder = nil
        isRecording = false
        startedAt = nil

        guard duration >= Self.minHoldDuration, let wav = recordingURL else {
            overlay.hide()
            cleanupRecordingFile()
            return
        }

        // The transcription job owns the audio file from here on and deletes it when done.
        recordingURL = nil
        let job = TranscriptionJob()
        transcription = job
        isTranscribing = true
        overlay.showTranscribing()

        let modelPath = self.modelPath
        let language = DictationSettings.language
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Self.transcribe(wav: wav, modelPath: modelPath, language: language, job: job)
            DispatchQueue.main.async { self?.finishTranscription(job, outcome) }
        }
    }

    private func finishTranscription(_ job: TranscriptionJob, _ outcome: TranscriptionOutcome) {
        // Cancelled (or superseded) jobs no longer match; drop their result.
        guard transcription === job else { return }
        transcription = nil
        isTranscribing = false
        overlay.hide()
        switch outcome {
        case .text(let text): paste(text)
        case .failed: overlay.flash("Transcription failed")
        case .empty, .cancelled: break
        }
    }

    /// Runs on a background queue; touches no manager state, only its arguments.
    private static func transcribe(wav: URL, modelPath: String, language: String, job: TranscriptionJob) -> TranscriptionOutcome {
        let outBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("switchboard-out-\(UUID().uuidString)").path
        let txtPath = outBase + ".txt"
        defer {
            try? FileManager.default.removeItem(at: wav)
            try? FileManager.default.removeItem(atPath: txtPath)
        }

        guard let cli = SwitchboardTools.findExecutable("whisper-cli") else { return .failed }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["-m", modelPath, "-f", wav.path, "-of", outBase, "-otxt", "-nt", "-l", language]
        // Discard output: unread pipes can fill (~64 KB) and deadlock waitUntilExit.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            guard try job.launch(process) else { return .cancelled }
        } catch {
            return .failed
        }
        process.waitUntilExit()

        if job.isCancelled { return .cancelled }
        guard process.terminationStatus == 0 else { return .failed }

        let text = (try? String(contentsOfFile: txtPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? .empty : .text(text)
    }

    private func paste(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)

        let src = CGEventSource(stateID: .hidSystemState)
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        vUp?.flags = .maskCommand
        vDown?.post(tap: .cghidEventTap)
        vUp?.post(tap: .cghidEventTap)
    }

    private func cleanupRecordingFile() {
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(atPath: url.path + ".txt")
        }
        recordingURL = nil
    }

}

// MARK: - Transcription job

private enum TranscriptionOutcome {
    case text(String)
    case empty
    case failed
    case cancelled
}

/// Lets the main thread cancel a whisper-cli run that a background thread launches.
/// `Process.terminate()` raises if the process was never launched, so launch and
/// cancel are serialized: once cancelled, `launch` refuses to start the process.
private final class TranscriptionJob {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Returns false (without launching) if the job was already cancelled.
    func launch(_ process: Process) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
        self.process = process
        return true
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }
}

// MARK: - Bottom overlay

private final class DictationOverlay {
    private enum Mode { case listening, transcribing }
    private enum Presentation { case icon(Mode), message(String) }

    private var panel: NSPanel?
    private var effectView: NSVisualEffectView?
    private var iconView: NSImageView?
    private var label: NSTextField?
    private var dot: NSView?
    private var flashTimer: Timer?
    private var presentation: Presentation?
    private var observers: [NSObjectProtocol] = []

    private let dotSize: CGFloat = 8
    private let iconSize: CGFloat = 17
    private let gap: CGFloat = 7
    private let pillW: CGFloat = 54
    private let pillH: CGFloat = 38
    private let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    init() {
        let remount: (Notification) -> Void = { [weak self] _ in self?.remountIfNeeded() }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: remount))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: remount))
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func showListening() { show(.listening) }
    func showTranscribing() { show(.transcribing) }

    func flash(_ text: String) {
        DispatchQueue.main.async { [self] in
            self.present(.message(text))
            let timer = Timer(timeInterval: 2.0, repeats: false) { [weak self] _ in self?.hide() }
            RunLoop.main.add(timer, forMode: .common)
            self.flashTimer = timer
        }
    }

    func hide() {
        DispatchQueue.main.async { [self] in
            self.flashTimer?.invalidate()
            self.flashTimer = nil
            self.presentation = nil
            self.discardPanel()
        }
    }

    private func show(_ mode: Mode) {
        DispatchQueue.main.async { [self] in
            self.present(.icon(mode))
        }
    }

    /// A panel kept for the life of a menu-bar app stops appearing: NSPanel hides
    /// on deactivate, and an ordered-out window's layers are purged after sleep.
    /// Build a new one whenever the indicator should be on screen.
    private func present(_ presentation: Presentation, keepFlashTimer: Bool = false) {
        if !keepFlashTimer {
            flashTimer?.invalidate()
            flashTimer = nil
        }
        self.presentation = presentation
        discardPanel()
        let p = makePanel()
        panel = p
        switch presentation {
        case .icon(let mode): layoutIcon(mode)
        case .message(let text): layoutMessage(text)
        }
        p.orderFrontRegardless()
        p.display()
    }

    private func remountIfNeeded() {
        guard let presentation else { return }
        present(presentation, keepFlashTimer: true)
    }

    private func discardPanel() {
        panel?.orderOut(nil)
        panel = nil
        effectView = nil
        iconView = nil
        label = nil
        dot = nil
    }

    private func layoutIcon(_ mode: Mode) {
        guard let p = panel, let effect = effectView, let dot, let iconView, let label else { return }

        label.isHidden = true
        iconView.isHidden = false
        dot.isHidden = false

        let symbol = mode == .listening ? "mic.fill" : "text.word.spacing"
        let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = .labelColor
        iconView.needsDisplay = true
        dot.layer?.backgroundColor = (mode == .listening ? NSColor.systemRed : NSColor.systemYellow).cgColor
        dot.needsDisplay = true

        placePill(width: pillW, height: pillH, on: p, effect: effect)

        let contentW = dotSize + gap + iconSize
        let startX = (pillW - contentW) / 2
        let midY = pillH / 2
        dot.frame = NSRect(x: startX, y: midY - dotSize / 2, width: dotSize, height: dotSize)
        iconView.frame = NSRect(x: startX + dotSize + gap, y: midY - iconSize / 2, width: iconSize, height: iconSize)
    }

    private func layoutMessage(_ text: String) {
        guard let p = panel, let effect = effectView, let dot, let iconView, let label else { return }

        iconView.isHidden = true
        dot.isHidden = true
        label.isHidden = false
        label.stringValue = text
        label.font = font
        label.textColor = .secondaryLabelColor

        let visible = overlayVisibleFrame()
        let maxW = min(320, visible.width * 0.72)
        let textW = min(maxW, ceil((text as NSString).size(withAttributes: [.font: font]).width) + 6)
        let width = max(pillW, textW + 28)
        let height = pillH

        placePill(width: width, height: height, on: p, effect: effect)
        label.frame = NSRect(x: 14, y: (height - 16) / 2, width: width - 28, height: 16)
    }

    private func placePill(width: CGFloat, height: CGFloat, on p: NSPanel, effect: NSVisualEffectView) {
        let visible = overlayVisibleFrame()
        let frame = NSRect(x: visible.midX - width / 2, y: visible.minY + 32, width: width, height: height)
        p.setFrame(frame, display: true)
        effect.frame = NSRect(origin: .zero, size: frame.size)
        effect.layer?.cornerRadius = height / 2
    }

    private func overlayVisibleFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        return screen?.visibleFrame ?? .zero
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.appearance = NSApp.effectiveAppearance
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true

        let effect = NSVisualEffectView(frame: .zero)
        effect.autoresizingMask = [.width, .height]
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        effectView = effect

        let dotView = NSView(frame: .zero)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = dotSize / 2
        effect.addSubview(dotView)
        dot = dotView

        let icon = NSImageView(frame: .zero)
        icon.imageScaling = .scaleProportionallyDown
        effect.addSubview(icon)
        iconView = icon

        let lbl = NSTextField(labelWithString: "")
        lbl.isBezeled = false
        lbl.drawsBackground = false
        lbl.isEditable = false
        lbl.alignment = .center
        lbl.lineBreakMode = .byTruncatingTail
        lbl.isHidden = true
        effect.addSubview(lbl)
        label = lbl

        p.contentView = effect
        return p
    }
}
