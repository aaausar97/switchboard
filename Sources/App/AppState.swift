import Foundation

class AppState {
    static let shared = AppState()
    var isRecording = false
    var recordingDuration: TimeInterval = 0
}
