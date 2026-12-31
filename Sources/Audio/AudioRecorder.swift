import AVFoundation
import Cocoa
import Foundation
import ScreenCaptureKit

/// Owns one recording's writer. ScreenCaptureKit delivers samples on `sampleQueue`
/// while the main thread finishes the file; `lock` makes append and finish mutually
/// exclusive, so no sample can reach a writer that is already finishing. Each
/// recording gets its own instance, so a new one can start while the old one drains.
private final class AudioWriterSession: NSObject, SCStreamOutput {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let lock = NSLock()
    private var sessionStarted = false
    private var finished = false

    init(url: URL) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 48000,
            AVEncoderBitRateKey: 128000
        ]
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "Switchboard", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: "Could not start audio writer"])
        }
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        lock.lock(); defer { lock.unlock() }
        guard !finished, writer.status == .writing else { return }
        if !sessionStarted {
            // Samples carry host-clock timestamps; anchor the file at the first one
            // instead of 0 so it doesn't open with a gap equal to system uptime.
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            sessionStarted = true
        }
        if input.isReadyForMoreMediaData { input.append(sampleBuffer) }
    }

    /// Returns true if any audio was captured and must be finalized.
    private func markFinished() -> Bool {
        lock.lock(); defer { lock.unlock() }
        finished = true
        return sessionStarted
    }

    /// Stops accepting samples and finalizes the file. Returns the saved URL, or nil if nothing was captured.
    func finish() async -> URL? {
        guard markFinished() else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        input.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        return writer.status == .completed ? url : nil
    }

    /// Discards a session that never started capturing.
    func abandon() {
        _ = markFinished()
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: url)
    }
}

/// Records system audio via ScreenCaptureKit's SCStream.
/// Saves to ~/Downloads/Switchboard/ as .m4a files.
/// Main-thread API; samples are handled on a private queue (see AudioWriterSession).
class SystemAudioRecorder: NSObject {
    private var stream: SCStream?
    private var session: AudioWriterSession?
    private var timer: Timer?
    private var startTime: Date?
    private var isRecording = false
    private var isStarting = false
    private let sampleQueue = DispatchQueue(label: "switchboard.audio.samples", qos: .userInitiated)

    /// Starts recording.
    /// - Parameters:
    ///   - onStart: Called on the main thread once the stream is running.
    ///   - onError: Called on the main thread if setup fails (e.g. permission denied).
    func startRecording(onStart: (() -> Void)? = nil, onError: (() -> Void)? = nil) {
        guard !isRecording, !isStarting else { return }
        isStarting = true

        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let dir = downloads.appendingPathComponent("Switchboard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = dir.appendingPathComponent("recording_\(df.string(from: Date())).m4a")

        Task { @MainActor [weak self] in
            var session: AudioWriterSession?
            var stream: SCStream?
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let display = content.displays.first else {
                    self?.isStarting = false
                    onError?()
                    return
                }

                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                // Audio only: SCStream still renders video frames, so shrink them to
                // a 2x2 pixel, 1 fps stream instead of a full-display 60 fps capture.
                config.width = 2
                config.height = 2
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                config.showsCursor = false

                let newSession = try AudioWriterSession(url: url)
                session = newSession
                let newStream = SCStream(filter: filter, configuration: config, delegate: nil)
                stream = newStream
                try newStream.addStreamOutput(newSession, type: .audio, sampleHandlerQueue: self?.sampleQueue)
                try await newStream.startCapture()

                guard let self else {
                    try? await newStream.stopCapture()
                    _ = await newSession.finish()
                    return
                }
                self.stream = newStream
                self.session = newSession
                self.isStarting = false
                self.startTime = Date()
                self.isRecording = true
                AppState.shared.isRecording = true

                let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                    guard let start = self?.startTime else { return }
                    AppState.shared.recordingDuration = Date().timeIntervalSince(start)
                }
                t.tolerance = 0.1
                RunLoop.main.add(t, forMode: .common)
                self.timer = t

                print("Recording started: \(url.path)")
                onStart?()
            } catch {
                print("Recording setup failed: \(error.localizedDescription)")
                // Release anything half-built so no file, writer, or stream is left behind.
                if let stream, let session { try? stream.removeStreamOutput(session, type: .audio) }
                session?.abandon()
                self?.isStarting = false
                onError?()
            }
        }
    }

    /// Stops recording. `completion` runs on the main thread once the file is finalized
    /// (immediately if nothing was recording), so callers like Quit can wait for it.
    func stopRecording(completion: (() -> Void)? = nil) {
        guard isRecording else { completion?(); return }

        // Update shared state immediately so the UI reflects the stop at once.
        isRecording = false
        AppState.shared.isRecording = false
        AppState.shared.recordingDuration = 0
        timer?.invalidate(); timer = nil

        // Capture references and clear instance vars so a new recording can start
        // without waiting for the async teardown to finish.
        let capturedStream = stream
        let capturedSession = session
        stream = nil; session = nil

        Task { @MainActor in
            // Stop the SCStream first so no further samples are produced, then finalize.
            try? await capturedStream?.stopCapture()
            if let capturedStream, let capturedSession {
                try? capturedStream.removeStreamOutput(capturedSession, type: .audio)
            }
            let saved = await capturedSession?.finish()
            print("Recording saved: \(saved?.path ?? "nothing captured")")
            completion?()
        }
    }
}
