import ApplicationServices
import Cocoa
import ScreenCaptureKit

class SwitchboardPermissions {
    private static var setupTimer: Timer?
    private static var alertIsShowing = false
    private static var onReadyCallback: (() -> Void)?
    private static var screenRecordingProbeStream: SCStream?
    private static var screenRecordingProbeHandler: ScreenRecordingProbeHandler?

    static var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    static var hasScreenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestMissingPermissions() -> Bool {
        if !hasAccessibility {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
        }
        return hasAccessibility
    }

    static func ensureRequiredPermissions(onReady: @escaping () -> Void) {
        if hasAccessibility {
            onReady()
            if !hasScreenRecording {
                requestScreenRecordingForThumbnails()
                DispatchQueue.main.async { showPermissionSetupAlert() }
            }
            return
        }

        onReadyCallback = onReady
        requestMissingPermissions()
        showPermissionSetupAlert()
        startPermissionPolling()
    }

    static func showSwitcherBlockedAlertIfNeeded() {
        guard !hasAccessibility else { return }
        showPermissionSetupAlert()
        startPermissionPolling()
    }

    private static func startPermissionPolling() {
        guard setupTimer == nil else { return }
        setupTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            if hasAccessibility {
                finishPermissionSetup()
            }
        }
        setupTimer?.tolerance = 0.5
        if let setupTimer { RunLoop.main.add(setupTimer, forMode: .common) }
    }

    private static func finishPermissionSetup() {
        setupTimer?.invalidate()
        setupTimer = nil
        let callback = onReadyCallback
        onReadyCallback = nil
        callback?()
        if !hasScreenRecording {
            requestScreenRecordingForThumbnails()
        }
    }

    private static func showPermissionSetupAlert() {
        let needsAccessibility = !hasAccessibility
        let needsScreenRecording = !hasScreenRecording
        guard !alertIsShowing, needsAccessibility || needsScreenRecording else { return }
        alertIsShowing = true

        let alert = NSAlert()
        alert.messageText = "Switchboard Needs Permissions"
        alert.informativeText = permissionMessage(
            needsAccessibility: needsAccessibility,
            needsScreenRecording: needsScreenRecording
        )
        if needsAccessibility { alert.addButton(withTitle: "Open Accessibility") }
        if needsScreenRecording { alert.addButton(withTitle: "Open Screen Recording") }
        alert.addButton(withTitle: "Check Again")
        alert.addButton(withTitle: "Quit")
        NSApp.activate()
        let response = alert.runModal()
        alertIsShowing = false

        let openedSettings = handlePermissionAlertResponse(response)

        if hasAccessibility {
            finishPermissionSetup()
        }

        guard !hasAccessibility || !hasScreenRecording else { return }

        let delay: TimeInterval = openedSettings ? 8 : 0.75
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            showPermissionSetupAlert()
        }
    }

    @discardableResult
    private static func handlePermissionAlertResponse(_ response: NSApplication.ModalResponse) -> Bool {
        var buttonIndex = 1
        var openedSettings = false
        if !hasAccessibility {
            if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + buttonIndex - 1 {
                openPrivacyPane("Privacy_Accessibility")
                openedSettings = true
            }
            buttonIndex += 1
        }
        if !hasScreenRecording {
            if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + buttonIndex - 1 {
                requestScreenRecordingForThumbnails()
                openPrivacyPane("Privacy_ScreenCapture")
                openedSettings = true
            }
            buttonIndex += 1
        }
        if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + buttonIndex {
            NSApp.terminate(nil)
        }
        return openedSettings
    }

    private static func permissionMessage(needsAccessibility: Bool, needsScreenRecording: Bool) -> String {
        var lines: [String] = []
        if needsAccessibility {
            lines.append("Option-Tab needs Accessibility to listen for the keyboard shortcut and switch windows.")
        }
        if needsScreenRecording {
            lines.append("Screen Recording is needed for live window thumbnails and system audio capture.")
        }
        if needsAccessibility && needsScreenRecording {
            lines.append("")
            lines.append("Grant Accessibility first, then Screen Recording.")
        }
        return lines.joined(separator: "\n")
    }

    static func requestScreenRecordingForThumbnails() {
        guard !hasScreenRecording else { return }
        CGRequestScreenCaptureAccess()
        triggerScreenRecordingRegistration()
    }

    private static func triggerScreenRecordingRegistration() {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else { return }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = max(1, Int(display.width))
                config.height = max(1, Int(display.height))
                config.showsCursor = false
                config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
                config.queueDepth = 1

                let handler = ScreenRecordingProbeHandler()
                let stream = SCStream(filter: filter, configuration: config, delegate: nil)
                screenRecordingProbeHandler = handler
                screenRecordingProbeStream = stream
                try stream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: .main)
                try await stream.startCapture()
                try await Task.sleep(nanoseconds: 800_000_000)
                try await stream.stopCapture()
                try stream.removeStreamOutput(handler, type: .screen)
                screenRecordingProbeStream = nil
                screenRecordingProbeHandler = nil
            } catch {
                // A denied capture is still useful: it forces macOS TCC to register the app.
                print("Switchboard: Screen Recording registration attempt: \(error.localizedDescription)")
                screenRecordingProbeStream = nil
                screenRecordingProbeHandler = nil
            }
        }
    }

    private static func openPrivacyPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}

private class ScreenRecordingProbeHandler: NSObject, SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {}
}
