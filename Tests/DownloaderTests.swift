import Foundation

// Regression tests for AudioDownloader: filename sanitizing, and the
// cancel-then-restart race (a cancelled job must never deliver into the next one).
// Needs the local server started by run-downloader-tests.sh (port in SB_TEST_PORT).

@main
struct DownloaderTests {
    static var failures = 0

    static func check(_ ok: Bool, _ name: String) {
        if ok { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
    }

    static func pump(timeout: TimeInterval, until condition: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    static func main() {
        sanitizerCases()
        cancelThenRestart()
        httpErrorIsNotSaved()
        print(failures == 0 ? "all downloader checks passed" : "\(failures) downloader check(s) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    static func sanitizerCases() {
        let cases: [(String, String?)] = [
            ("song.mp3", "song.mp3"),
            ("../../.zshrc", "zshrc"),
            ("2024-01-01/../../../etc/passwd", "passwd"),
            ("..\\..\\evil.mp3", "evil.mp3"),
            ("/abs/path/a.m4a", "a.m4a"),
            ("..", nil),
            ("...", nil),
            ("", nil),
            ("   ", nil),
            ("a\u{0}b.mp3", "ab.mp3"),
            ("a:b.mp3", "ab.mp3"),
            (String(repeating: "x", count: 500), String(repeating: "x", count: 200)),
        ]
        for (input, expected) in cases {
            check(AudioDownloader.sanitizedFilename(input) == expected, "sanitize \(input.prefix(30).debugDescription)")
        }
    }

    static func cancelThenRestart() {
        guard let port = ProcessInfo.processInfo.environment["SB_TEST_PORT"] else {
            check(false, "SB_TEST_PORT not set"); return
        }
        let tag = UUID().uuidString.prefix(8)
        let slow = "http://127.0.0.1:\(port)/slow-\(tag).mp3"   // server holds this for ~3s
        let fast = "http://127.0.0.1:\(port)/fast-\(tag).mp3"   // server answers at once
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Switchboard")
        defer {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.contains(String(tag)) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            }
        }

        let d = AudioDownloader.shared
        var first: [String] = [], second: [String] = []
        var secondURL: URL?
        func label(_ r: DownloadResult) -> String {
            switch r { case .success: return "success"; case .failure: return "failure"; case .cancelled: return "cancelled" }
        }

        d.startDownload(urlString: slow) { first.append(label($0)) }
        pump(timeout: 0.3)
        check(d.isDownloading, "slow download in flight")

        d.cancelDownload()
        check(first == ["cancelled"], "cancel delivers .cancelled synchronously, exactly once")
        check(!d.isDownloading, "cancel clears downloading state")

        d.startDownload(urlString: fast) { r in
            second.append(label(r))
            if case .success(let url) = r { secondURL = url }
        }
        pump(timeout: 10) { !second.isEmpty }
        check(second == ["success"], "restarted download completes with its own result")
        check(secondURL.map { FileManager.default.fileExists(atPath: $0.path) && $0.lastPathComponent.contains("fast-\(tag)") } == true,
              "restarted download saved its own file")

        // Let the cancelled slow request's late callbacks arrive; they must be ignored.
        pump(timeout: 4)
        check(first == ["cancelled"], "cancelled job never delivers a second result")
        check(second == ["success"], "late callbacks do not touch the new job")
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.contains("slow-\(tag)") }
        check(leftovers.isEmpty, "cancelled download leaves no file")
    }

    static func httpErrorIsNotSaved() {
        guard let port = ProcessInfo.processInfo.environment["SB_TEST_PORT"] else {
            check(false, "SB_TEST_PORT not set"); return
        }
        let tag = UUID().uuidString.prefix(8)
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Switchboard")
        defer {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.contains(String(tag)) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            }
        }

        var message: String?
        var saved: URL?
        var done = false
        AudioDownloader.shared.startDownload(urlString: "http://127.0.0.1:\(port)/missing-\(tag).mp3") { r in
            switch r {
            case .failure(let m): message = m
            case .success(let u): saved = u
            case .cancelled: break
            }
            done = true
        }
        pump(timeout: 10) { done }
        check(message?.contains("404") == true, "HTTP 404 reports a failure naming the status")
        check(saved == nil, "HTTP 404 body is not delivered as a download")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.contains(String(tag)) }
        check(files.isEmpty, "HTTP 404 body is not saved to disk")
    }
}
