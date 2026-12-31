import Foundation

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
