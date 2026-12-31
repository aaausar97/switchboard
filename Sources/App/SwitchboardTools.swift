import Foundation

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
