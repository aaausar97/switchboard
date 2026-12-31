import Foundation

@main
struct FilenameSanitizerTests {
    static func main() {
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
        var failures = 0
        for (input, expected) in cases {
            let got = AudioDownloader.sanitizedFilename(input)
            if got != expected {
                failures += 1
                print("FAIL: \(input.debugDescription) -> \(String(describing: got)), expected \(String(describing: expected))")
            }
        }
        print("\(cases.count - failures)/\(cases.count) filename cases passed")
        exit(failures == 0 ? 0 : 1)
    }
}
