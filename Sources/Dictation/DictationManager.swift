import ApplicationServices
import AVFoundation
import Cocoa

/// Push-to-talk dictation: records the microphone, transcribes with a `whisper-cli` subprocess, pastes the text.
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
