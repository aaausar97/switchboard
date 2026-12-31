import Foundation

// MARK: - CLI tool discovery (menu-bar apps get a minimal PATH)

enum SwitchboardTools {
    static let homebrewSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    static func findExecutable(_ name: String) -> String? {
        for dir in homebrewSearchPaths {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    static func augmentedPATH() -> String {
        let extra = homebrewSearchPaths.prefix(2).joined(separator: ":")
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return path.isEmpty ? "\(extra):/usr/bin:/bin" : "\(extra):\(path)"
    }
}

// MARK: - Download State

enum DownloadResult {
    case success(URL)
    case failure(String)
    case cancelled
}

// MARK: - Audio Downloader

/// Downloads audio from a URL to ~/Downloads/Switchboard.
/// Supports direct audio file URLs via URLSession and media page URLs
/// (YouTube, Vimeo, SoundCloud, etc.) via yt-dlp + ffmpeg if installed.
///
/// Threading: every property is confined to the main thread. The URLSession delegate
/// queue is the main queue, and yt-dlp pipe/termination callbacks hop to main before
/// touching state. Callbacks that belong to a cancelled job are recognised by identity
/// (`downloadTask` / `ytDlpProcess` no longer match) and ignored, so a cancelled job can
/// never deliver into a newer one.
class AudioDownloader: NSObject {
    static let shared = AudioDownloader()

    private(set) var isDownloading = false

    /// Called on the main thread with progress 0.0–1.0, or nil when indeterminate.
    var onProgress: ((Double?) -> Void)?

    private var downloadTask: URLSessionDownloadTask?
    private var ytDlpProcess: Process?

    private var completionHandler: ((DownloadResult) -> Void)?
    private var downloadDestination: URL?
    private var directDownloadURL: URL?
    private var directDownloadFailure: String?
    // yt-dlp writes .part/.ytdl and intermediate files here, so a cancelled or failed
    // job leaves nothing behind in the user's folder; the finished file is moved out.
    private var ytDlpTempDir: URL?

    // Tail of yt-dlp output, kept for error reporting. Bounded so a long download can't grow it.
    private var ytDlpOutputBuffer = ""
    private static let maxOutputBytes = 16_384

    // Delegate callbacks are delivered on the main queue (see threading note above).
    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }()

    // MARK: - Public API

    func startDownload(urlString: String, completion: @escaping (DownloadResult) -> Void) {
        guard !isDownloading else {
            completion(.failure("A download is already in progress."))
            return
        }

        let trimmed = sanitizeURLString(urlString)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https" else {
            completion(.failure("Please enter a valid http or https URL."))
            return
        }

        if isDrmProtected(url: url) {
            completion(.failure("This URL is from a DRM-protected service (Spotify, Apple Music). Encrypted streams cannot be downloaded as audio files."))
            return
        }

        isDownloading = true
        completionHandler = completion

        let dest = recordingsDirectory()

        if isDirectAudioURL(url) {
            downloadDirect(url: url, destination: dest)
        } else {
            downloadWithYtDlp(url: url, destination: dest)
        }
    }

    func cancelDownload() {
        guard isDownloading else { return }
        let task = downloadTask
        let process = ytDlpProcess
        let handler = completionHandler
        let tempDir = ytDlpTempDir
        // Detach first so late callbacks from the cancelled job no longer match current state.
        resetJobState()
        onProgress = nil
        task?.cancel()
        if let process, process.isRunning { process.terminate() }
        // Also removed by the termination handler once yt-dlp exits; this covers quitting first.
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        handler?(.cancelled)
    }

    // MARK: - Destination

    private func recordingsDirectory() -> URL {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Switchboard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - URL Classification

    private let directAudioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff", "aif", "wma", "alac"
    ]

    private func isDirectAudioURL(_ url: URL) -> Bool {
        directAudioExtensions.contains(url.pathExtension.lowercased())
    }

    private func isDrmProtected(url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let drmHosts = ["open.spotify.com", "spotify.com", "music.apple.com", "itunes.apple.com"]
        return drmHosts.contains(where: { host == $0 || host.hasSuffix(".\($0)") })
    }

    /// Strip invisible clipboard junk that can make URL(string:) fail on the first paste.
    private func sanitizeURLString(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Zero-width spaces, BOM, and other invisible Unicode often ride along from browsers.
        let invisibles = CharacterSet(charactersIn: "\u{FEFF}\u{200B}\u{200C}\u{200D}\u{2060}")
        s = s.unicodeScalars.filter { !invisibles.contains($0) }.map(String.init).joined()
        // Trailing punctuation copied from markdown or messages.
        while let last = s.last, "),.;]>'\"".contains(last) { s.removeLast() }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Direct File Download (delegate-based for progress)

    private func downloadDirect(url: URL, destination: URL) {
        let filename = outputFilename(from: url, response: nil)
        downloadDestination = destination.appendingPathComponent(filename)
        directDownloadURL = nil

        onProgress?(nil)

        let task = session.downloadTask(with: url)
        downloadTask = task
        task.resume()
    }

    private func outputFilename(from url: URL, response: URLResponse?) -> String {
        if let http = response as? HTTPURLResponse,
           let cd = http.value(forHTTPHeaderField: "Content-Disposition"),
           let name = contentDispositionFilename(cd),
           let safe = Self.sanitizedFilename(name) {
            return timestampedName(safe)
        }
        if let safe = Self.sanitizedFilename(url.lastPathComponent) {
            return timestampedName(safe)
        }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return "download_\(df.string(from: Date())).m4a"
    }

    /// Reduce an untrusted (URL or server-supplied) name to a single safe path component.
    /// Returns nil when nothing usable remains. Prevents writing outside the output folder.
    static func sanitizedFilename(_ raw: String) -> String? {
        let lastComponent = raw.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let cleaned = String(lastComponent.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != ":"
        }.map(Character.init))
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(200))
    }

    private func contentDispositionFilename(_ header: String) -> String? {
        for part in header.components(separatedBy: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename=") {
                return trimmed.dropFirst("filename=".count)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
        }
        return nil
    }

    private func timestampedName(_ name: String) -> String {
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let ts = df.string(from: Date())
        if name.prefix(10).contains("-") && name.prefix(4).allSatisfy({ $0.isNumber }) {
            return name
        }
        return "download_\(ts)_\(name)"
    }

    // MARK: - yt-dlp / ffmpeg Download

    private func downloadWithYtDlp(url: URL, destination: URL) {
        guard let ytDlpPath = SwitchboardTools.findExecutable("yt-dlp") else {
            deliverResult(.failure("yt-dlp is not installed.\n\nInstall with:\n  brew install yt-dlp ffmpeg\n\nThen try again."))
            return
        }

        guard let ffmpegPath = SwitchboardTools.findExecutable("ffmpeg") else {
            deliverResult(.failure("ffmpeg is required by yt-dlp to extract audio, but it is not installed.\n\nInstall with:\n  brew install ffmpeg\n\nThen try again."))
            return
        }
        // GUI apps don't inherit Homebrew's PATH, so yt-dlp can't find ffmpeg on its own.
        // Pass the directory explicitly and augment the subprocess environment.
        let ffmpegDir = URL(fileURLWithPath: ffmpegPath).deletingLastPathComponent().path

        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = df.string(from: Date())
        let outputTemplate = "download_\(timestamp)_%(title)s.%(ext)s"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("switchboard-ytdlp-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        ytDlpTempDir = tempDir

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ytDlpPath)
        process.environment = augmentedEnvironment()
        process.arguments = [
            "--ffmpeg-location", ffmpegDir,
            "--extract-audio",
            "--audio-format", "mp3",
            "--audio-quality", "320K",
            "--postprocessor-args", "ffmpeg:-b:a 320k",
            "--paths", "home:\(destination.path)",
            "--paths", "temp:\(tempDir.path)",
            "--output", outputTemplate,
            "--no-playlist",
            url.absoluteString
        ]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        ytDlpOutputBuffer = ""

        // Read yt-dlp output as it arrives. Runs on a background queue: parse there,
        // then hop to main with the text and latest progress.
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let progress = text.components(separatedBy: "\n").compactMap(Self.parseYtDlpProgress).last
            DispatchQueue.main.async {
                guard let self, let process, self.ytDlpProcess === process else { return }
                self.appendYtDlpOutput(text)
                if let progress { self.onProgress?(progress) }
            }
        }

        process.terminationHandler = { [weak self] proc in
            // Stop the readability handler first, then drain whatever bytes remain
            // in the pipe buffer that the handler may not have read yet.
            pipe.fileHandleForReading.readabilityHandler = nil
            let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
            // Whatever the outcome (success, failure, cancel), the scratch files go.
            try? FileManager.default.removeItem(at: tempDir)
            DispatchQueue.main.async {
                // A cancelled (or superseded) job no longer matches; its result is dropped.
                guard let self, self.ytDlpProcess === proc else { return }
                if let text = String(data: remaining, encoding: .utf8), !text.isEmpty {
                    self.appendYtDlpOutput(text)
                }

                if proc.terminationStatus == 0 {
                    let file = self.findLatestDownload(in: destination, after: timestamp)
                    self.deliverResult(.success(file ?? destination))
                } else {
                    let hint = self.ytDlpErrorHint(from: self.ytDlpOutputBuffer, url: url)
                    self.deliverResult(.failure(hint))
                }
            }
        }

        do {
            // Assigned before run(): the termination handler only inspects it on main, later.
            ytDlpProcess = process
            try process.run()
            onProgress?(nil)
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            try? FileManager.default.removeItem(at: tempDir)
            deliverResult(.failure("Failed to launch yt-dlp: \(error.localizedDescription)"))
        }
    }

    private func appendYtDlpOutput(_ text: String) {
        ytDlpOutputBuffer.append(text)
        if ytDlpOutputBuffer.utf8.count > Self.maxOutputBytes {
            ytDlpOutputBuffer = String(ytDlpOutputBuffer.suffix(Self.maxOutputBytes / 2))
        }
    }

    private static func parseYtDlpProgress(from line: String) -> Double? {
        guard line.contains("[download]") else { return nil }
        // Match "45.2%" or "100%"
        guard let pctRange = line.range(of: #"\d+\.?\d*(?=%)"#, options: .regularExpression) else { return nil }
        return Double(line[pctRange]).map { min($0 / 100.0, 1.0) }
    }

    private func findLatestDownload(in directory: URL, after timestamp: String) -> URL? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey],
            options: .skipsHiddenFiles
        ) else { return nil }
        return files
            .filter { $0.lastPathComponent.hasPrefix("download_\(timestamp)") }
            .sorted {
                // Prefer the final mp3 over any leftover intermediate file.
                let aIsMp3 = $0.pathExtension.lowercased() == "mp3"
                let bIsMp3 = $1.pathExtension.lowercased() == "mp3"
                if aIsMp3 != bIsMp3 { return aIsMp3 }
                let da = (try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                let db = (try? $1.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return da > db
            }
            .first
    }

    private func augmentedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = SwitchboardTools.augmentedPATH()
        return env
    }

    // MARK: - Error Hinting

    private func ytDlpErrorHint(from output: String, url: URL) -> String {
        let lower = output.lowercased()

        // ffmpeg missing at post-processing time (common when launched from Finder, not Terminal).
        if lower.contains("ffmpeg not found") || lower.contains("ffprobe and ffmpeg not found")
            || lower.contains("ffmpeg-location") {
            return "ffmpeg was not found by yt-dlp during audio conversion.\n\nInstall or update with:\n  brew install ffmpeg\n\nThen relaunch Switchboard and try again."
        }
        // yt-dlp itself needs updating (YouTube changes its player frequently).
        if lower.contains("nsig function") || lower.contains("player function")
            || lower.contains("could not find js function")
            || lower.contains("unrecognized option") || lower.contains("unrecognized arguments") {
            return "yt-dlp needs to be updated to handle this URL.\n\nRun:\n  brew upgrade yt-dlp\n\nThen try again."
        }
        // Unsupported site.
        if lower.contains("is not a supported url") || lower.contains("unsupported url") {
            return "yt-dlp does not support this URL.\n\nSupported sources: YouTube, Vimeo, SoundCloud, Bandcamp, and many others."
        }
        // No downloadable audio stream.
        if lower.contains("requested format is not available") || lower.contains("no video formats found") {
            return "yt-dlp could not find a downloadable audio stream at this URL."
        }
        // Auth / bot-check.
        if lower.contains("sign in to confirm") || lower.contains("confirm you") {
            return "YouTube is asking for a sign-in check.\n\nTry running this URL in a browser first, then retry."
        }
        // Private or login-gated.
        if lower.contains("private video") || lower.contains("members only")
            || lower.contains("this video is unavailable") {
            return "This video is private or members-only. yt-dlp cannot access it without credentials."
        }
        // Geo-block / copyright.
        if lower.contains("not available in your country") || lower.contains("geographic")
            || lower.contains("copyright") {
            return "This content is blocked or unavailable in your region."
        }
        // HTTP-level errors — match only the exact HTTP status strings, not loose "not found".
        // YouTube 403s are almost always a stale player client, not auth.
        if lower.contains("http error 403") || lower.contains("403 forbidden") {
            let host = url.host?.lowercased() ?? ""
            if host.contains("youtube") || host.contains("youtu.be") {
                return "YouTube blocked this download (HTTP 403). This usually means yt-dlp is out of date.\n\nRun:\n  brew upgrade yt-dlp\n\nThen try again."
            }
            return "Access denied (HTTP 403). The content may require authentication."
        }
        if lower.contains("http error 404") || lower.contains("404 not found") {
            return "Content not found (HTTP 404). Check that the URL is correct."
        }
        if lower.contains("http error 429") || lower.contains("too many requests") {
            return "YouTube rate-limited this request (HTTP 429). Wait a few minutes and try again."
        }

        // Fall through — show the raw yt-dlp output so the error is always diagnosable.
        let excerpt = output.isEmpty ? "No details available." : String(output.suffix(500))
        return "yt-dlp encountered an error:\n\n\(excerpt)"
    }

    // MARK: - State

    private func resetJobState() {
        isDownloading = false
        downloadTask = nil
        ytDlpProcess = nil
        completionHandler = nil
        downloadDestination = nil
        directDownloadURL = nil
        directDownloadFailure = nil
        ytDlpTempDir = nil
        ytDlpOutputBuffer = ""
    }

    /// Capture and clear the completion handler before calling it so it's always called exactly once.
    private func deliverResult(_ result: DownloadResult) {
        let handler = completionHandler
        resetJobState()
        DispatchQueue.main.async { handler?(result) }
    }

    static func httpFailureMessage(statusCode: Int) -> String {
        switch statusCode {
        case 401, 403: return "Access denied (HTTP \(statusCode)). The content may require authentication."
        case 404, 410: return "Content not found (HTTP \(statusCode)). Check that the URL is correct."
        case 429: return "Rate-limited by the server (HTTP 429). Wait a few minutes and try again."
        default: return "The server returned HTTP \(statusCode) instead of audio."
        }
    }
}

// MARK: - URLSessionDownloadDelegate (main queue)

extension AudioDownloader: URLSessionDownloadDelegate {

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard downloadTask === self.downloadTask else { return }
        let progress: Double? = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : nil
        onProgress?(progress)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // The temp file is deleted when this returns, so move it synchronously.
        guard downloadTask === self.downloadTask, let dest = downloadDestination else { return }
        // An error page (404, 403, ...) is not audio; don't save it under an audio name.
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            directDownloadFailure = Self.httpFailureMessage(statusCode: http.statusCode)
            return
        }
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            directDownloadURL = dest
        } catch {
            directDownloadURL = nil
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // A cancelled or superseded task no longer matches the current job.
        guard task === downloadTask else { return }
        if let error {
            deliverResult(.failure(error.localizedDescription))
            return
        }
        if let failure = directDownloadFailure {
            deliverResult(.failure(failure))
            return
        }
        if let url = directDownloadURL {
            deliverResult(.success(url))
        } else {
            deliverResult(.failure("Download failed: could not save the file."))
        }
    }
}
