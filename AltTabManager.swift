import ApplicationServices
import Cocoa
import CoreGraphics
import ScreenCaptureKit

// MARK: - App State
class AppState {
    static let shared = AppState()
    var isRecording = false
    var recordingDuration: TimeInterval = 0
}

// MARK: - Window Info
struct WindowInfo {
    let windowID: CGWindowID
    let title: String, appName: String
    let bounds: CGRect
    let pid: pid_t
}

private struct AltTabLayout {
    let columns: Int
    let thumbnailSize: CGSize
    let panelSize: CGSize
    let contentSize: CGSize
    let needsScroll: Bool
    let padding: CGFloat
    let gap: CGFloat
    let labelHeight: CGFloat
    let labelGap: CGFloat
}

// MARK: - Thumbnail Cache
class ThumbnailCache {
    static let shared = ThumbnailCache()
    // Written by capture tasks off the main thread and read by the UI, so every access takes the lock.
    private let lock = NSLock()
    private var cache: [CGWindowID: (image: NSImage, capturedAt: Date)] = [:]
    private let maxEntries = 48
    private let maxAge: TimeInterval = 1.25

    func get(_ id: CGWindowID) -> NSImage? {
        lock.lock(); defer { lock.unlock() }
        return cache[id]?.image
    }

    func isFresh(_ id: CGWindowID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let entry = cache[id] else { return false }
        return Date().timeIntervalSince(entry.capturedAt) < maxAge
    }

    func set(_ id: CGWindowID, image: NSImage) {
        lock.lock(); defer { lock.unlock() }
        if cache[id] == nil, cache.count >= maxEntries,
           let oldest = cache.min(by: { $0.value.capturedAt < $1.value.capturedAt })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[id] = (image, Date())
    }

    /// Drops thumbnails of windows that no longer exist.
    func retain(only ids: Set<CGWindowID>) {
        lock.lock(); defer { lock.unlock() }
        cache = cache.filter { ids.contains($0.key) }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
    }
}

// MARK: - Settings
class AltTabSettings {
    static let shared = AltTabSettings()

    private static let defaultExclusions: Set<String> = [
        "Stickies", "Window Server", "SystemUIServer",
        "ControlCenter", "Spotlight", "loginwindow",
        "Notification Centre", "NotificationCenter", "Notification Center",
        "Widgets", "WidgetBoard", "widgetsimulator",
    ]
    private let key = "SwitchboardExcludedApps"

    // didSet writes to UserDefaults so exclusions survive relaunch.
    // Swift calls didSet for in-place Set mutations (insert/remove) too.
    var excludedAppNames: Set<String> {
        didSet { UserDefaults.standard.set(Array(excludedAppNames), forKey: key) }
    }

    private init() {
        if let saved = UserDefaults.standard.array(forKey: key) as? [String] {
            excludedAppNames = Set(saved)
        } else {
            excludedAppNames = Self.defaultExclusions
        }
    }
}

// MARK: - Permissions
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

// MARK: - AltTab Manager
class AltTabManager: NSObject {
    private var altTabPanel: NSPanel?
    private var selectedIndex = 0
    private var windows: [WindowInfo] = []
    private var thumbnailViews: [NSImageView] = []
    private var thumbnailViewsByWindowID: [CGWindowID: NSImageView] = [:]
    private var labelViews: [NSTextField] = []
    private var tileViews: [ThumbnailTileView] = []
    private var isShowing = false
    private var isProcessingHotkey = false
    private var optionKeyHeld = false
    private var lastOptionTabAt: TimeInterval = 0
    private var initialMouseLocation: CGPoint?
    private var mouseSelectionEnabled = false
    private var captureTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var globalKeyMonitor: Any?
    private var permissionMonitorTimer: Timer?
    private var isHandlingPermissionLoss = false
    private var spaceChangeWorkItem: DispatchWorkItem?
    private var spaceChangePreviousWindowIDs: Set<CGWindowID> = []
    private var optimisticallyClosingWindowIDs = Set<CGWindowID>()
    private var dismissSwitcherOnOptionRelease = false
    private var dictationSpaceHeld = false
    private var cacheEvictionWorkItem: DispatchWorkItem?

    var onOptionSpaceDown: (() -> Void)?
    var onOptionSpaceUp: (() -> Void)?
    var onOptionReleasedDuringDictation: (() -> Void)?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    deinit {
        captureTask?.cancel(); refreshTask?.cancel()
        teardownHotkeyMonitoring(stopPermissionMonitor: true)
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func registerHotkey() {
        guard SwitchboardPermissions.hasAccessibility else {
            startPermissionMonitor()
            return
        }
        guard eventTap == nil else { return }
        let eventTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .mouseMoved]
        let mask: CGEventMask = eventTypes.reduce(0) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let tap = makeEventTap(at: .cghidEventTap, mask: mask) ?? makeEventTap(at: .cgSessionEventTap, mask: mask) else {
            print("Switchboard: CGEvent tap failed — grant Accessibility")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap; eventTapSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            self?.handleGlobalNSEvent(event)
        }
        startPermissionMonitor()
        print("Switchboard: hotkey ready")
    }

    private func startPermissionMonitor() {
        guard permissionMonitorTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.syncPermissionState()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        permissionMonitorTimer = timer
    }

    private func syncPermissionState() {
        if SwitchboardPermissions.hasAccessibility {
            isHandlingPermissionLoss = false
            if eventTap == nil {
                registerHotkey()
            }
            return
        }

        handleAccessibilityRevoked()
    }

    private func handleAccessibilityRevoked() {
        guard !isHandlingPermissionLoss else { return }
        isHandlingPermissionLoss = true
        hideAltTab()
        optionKeyHeld = false
        isProcessingHotkey = false
        teardownHotkeyMonitoring(stopPermissionMonitor: false)
        print("Switchboard: Accessibility permission revoked; released keyboard and mouse hooks")
    }

    private func teardownHotkeyMonitoring(stopPermissionMonitor: Bool) {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapSource, .commonModes)
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
        }
        eventTap = nil
        eventTapSource = nil
        globalKeyMonitor = nil

        if stopPermissionMonitor {
            permissionMonitorTimer?.invalidate()
            permissionMonitorTimer = nil
        }
    }

    private func makeEventTap(at location: CGEventTapLocation, mask: CGEventMask) -> CFMachPort? {
        CGEvent.tapCreate(
            tap: location, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, ctx in
                let manager = Unmanaged<AltTabManager>.fromOpaque(ctx!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if SwitchboardPermissions.hasAccessibility {
                        if let tap = manager.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                    } else {
                        DispatchQueue.main.async { manager.handleAccessibilityRevoked() }
                    }
                    return Unmanaged.passUnretained(event)
                }
                return manager.handleCGEvent(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
    }

    private func handleGlobalNSEvent(_ event: NSEvent) {
        if event.type == .flagsChanged {
            handleModifierFlagsChanged(optionDown: event.modifierFlags.contains(.option))
            return
        }
        if event.type == .keyDown,
           event.keyCode == 13,
           event.modifierFlags.contains(.option),
           isShowing {
            DispatchQueue.main.async { [weak self] in self?.closeSelectedWindow() }
            return
        }
        if !isShowing, event.modifierFlags.contains(.option), event.keyCode == 49 {
            if event.type == .keyDown {
                dictationSpaceHeld = true
                DispatchQueue.main.async { [weak self] in self?.onOptionSpaceDown?() }
            } else if event.type == .keyUp, dictationSpaceHeld {
                dictationSpaceHeld = false
                DispatchQueue.main.async { [weak self] in self?.onOptionSpaceUp?() }
            }
            return
        }
        guard event.type == .keyDown,
              event.keyCode == 48,
              event.modifierFlags.contains(.option) else { return }
        triggerOptionTab()
    }

    private func triggerOptionTab() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastOptionTabAt > 0.08 else { return }
        lastOptionTabAt = now
        optionKeyHeld = true
        initialMouseLocation = NSEvent.mouseLocation
        mouseSelectionEnabled = false
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isProcessingHotkey else { return }
            self.isProcessingHotkey = true
            if self.isShowing {
                self.selectedIndex = (self.selectedIndex + 1) % max(self.windows.count, 1)
                self.updateSelection()
            } else {
                self.showAltTab()
            }
            self.isProcessingHotkey = false
        }
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Mouse events only matter while the switcher is up. Bail before the Accessibility
        // check so a global mouse-move stream costs nothing the rest of the time.
        if !isShowing, type == .mouseMoved || type == .leftMouseDown {
            return Unmanaged.passUnretained(event)
        }
        guard SwitchboardPermissions.hasAccessibility else {
            DispatchQueue.main.async { [weak self] in self?.handleAccessibilityRevoked() }
            return Unmanaged.passUnretained(event)
        }

        if type == .mouseMoved, isShowing {
            handleSwitcherMouseMoved(at: event.location)
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseDown, isShowing {
            if handleSwitcherMouseDown(at: event.location) {
                return nil
            }
        }
        if type == .flagsChanged {
            let optionNow = event.flags.contains(.maskAlternate)
            if !optionNow, dictationSpaceHeld {
                dictationSpaceHeld = false
                // This flag is for the switcher chord. Leaving it set made a later
                // Space, with Option already up, start dictation.
                optionKeyHeld = false
                DispatchQueue.main.async { [weak self] in self?.onOptionReleasedDuringDictation?() }
                return nil
            }
            if handleModifierFlagsChanged(optionDown: optionNow) {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        if type == .keyUp {
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            if kc == 49, dictationSpaceHeld {
                dictationSpaceHeld = false
                DispatchQueue.main.async { [weak self] in self?.onOptionSpaceUp?() }
                return nil
            }
        }
        if type == .keyDown {
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            // optionKeyHeld stays true across the switcher. Dictation has to follow
            // the key that is actually down, or Space alone opens the pill.
            let optionDown = event.flags.contains(.maskAlternate) || isOptionPhysicallyDown
            if !isShowing, optionDown, kc == 49 {
                if !dictationSpaceHeld, !isRepeat {
                    dictationSpaceHeld = true
                    DispatchQueue.main.async { [weak self] in self?.onOptionSpaceDown?() }
                }
                if dictationSpaceHeld { return nil }
            }
            if optionDown && kc == 48 {
                triggerOptionTab()
                return nil
            }
            if optionDown && kc == 13, isShowing {
                DispatchQueue.main.async { [weak self] in self?.closeSelectedWindow() }
                return nil
            }
            if kc == 53, isShowing { DispatchQueue.main.async { [weak self] in self?.hideAltTab() }; return nil }
            if (kc == 36 || kc == 76), isShowing { DispatchQueue.main.async { [weak self] in self?.activateSelectedAndHide() }; return nil }
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - Show Panel (adaptive grid layout)

    func showAltTab() {
        guard SwitchboardPermissions.hasAccessibility else {
            SwitchboardPermissions.showSwitcherBlockedAlertIfNeeded()
            return
        }
        SwitchboardPermissions.requestScreenRecordingForThumbnails()
        refreshTask?.cancel()
        windows = getWindows()
        guard !windows.isEmpty else { return }
        cacheEvictionWorkItem?.cancel(); cacheEvictionWorkItem = nil
        ThumbnailCache.shared.retain(only: Set(windows.map(\.windowID)))
        initialMouseLocation = NSEvent.mouseLocation
        mouseSelectionEnabled = false
        dismissSwitcherOnOptionRelease = false
        selectedIndex = 0; isShowing = true
        renderPanel(restartCapture: true)
    }

    @discardableResult
    private func handleModifierFlagsChanged(optionDown: Bool) -> Bool {
        if !optionDown {
            spaceChangeWorkItem?.cancel()
            spaceChangeWorkItem = nil
        }
        if isShowing && !optionDown && (dismissSwitcherOnOptionRelease || optionKeyHeld) {
            dismissSwitcherOnOptionRelease = false
            optionKeyHeld = false
            DispatchQueue.main.async { [weak self] in self?.activateSelectedAndHide() }
            return true
        }
        optionKeyHeld = optionDown
        return false
    }

    private var isOptionPhysicallyDown: Bool {
        CGEventSource.flagsState(.hidSystemState).contains(.maskAlternate)
    }

    private func renderPanel(restartCapture: Bool, animated: Bool = false) {
        guard isShowing, !windows.isEmpty else { return }

        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let screen = preferredScreen()?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let layout = computeLayout(for: windows, in: screen)

        let x = screen.origin.x + (screen.width - layout.panelSize.width) / 2
        let y = screen.origin.y + (screen.height - layout.panelSize.height) / 2
        let frame = NSRect(origin: CGPoint(x: x, y: y), size: layout.panelSize)

        let panel = altTabPanel ?? NSPanel(contentRect: frame,
            styleMask: [.nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        if altTabPanel == nil {
            panel.level = .screenSaver
            // Stay on the active Space only — canJoinAllSpaces made the panel visible
            // on every desktop during swipes, causing flash/duplicate artifacts.
            panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            panel.titlebarAppearsTransparent = true; panel.titleVisibility = .hidden
            panel.isMovableByWindowBackground = false; panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
        } else if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .clear

        let gridView = NSView(frame: NSRect(origin: .zero, size: layout.contentSize))
        gridView.wantsLayer = true
        gridView.layer?.cornerRadius = 18
        gridView.layer?.masksToBounds = false
        buildGrid(in: gridView, layout: layout, isDark: isDark)

        let backdrop = makePanelBackdrop(size: layout.panelSize, isDark: isDark)
        if layout.needsScroll {
            let scroll = NSScrollView(frame: NSRect(origin: .zero, size: layout.panelSize))
            scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            scroll.documentView = gridView
            backdrop.addSubview(scroll)
            let topOrigin = max(0, layout.contentSize.height - layout.panelSize.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: topOrigin))
            scroll.reflectScrolledClipView(scroll.contentView)
        } else {
            backdrop.addSubview(gridView)
        }
        panel.contentView = backdrop

        panel.orderFrontRegardless(); panel.makeKey(); altTabPanel = panel

        if restartCapture && SwitchboardPermissions.hasScreenRecording {
            captureThumbnails(thumbW: layout.thumbnailSize.width, thumbH: layout.thumbnailSize.height)
            startBackgroundRefresh(thumbW: layout.thumbnailSize.width, thumbH: layout.thumbnailSize.height)
        }
    }

    private func makePanelBackdrop(size: CGSize, isDark: Bool) -> NSView {
        let shell = NSView(frame: NSRect(origin: .zero, size: size))
        shell.wantsLayer = true
        shell.layer?.cornerRadius = 22
        shell.layer?.masksToBounds = false
        shell.layer?.shadowColor = NSColor.black.cgColor
        shell.layer?.shadowOpacity = isDark ? 0.34 : 0.18
        shell.layer?.shadowRadius = 28
        shell.layer?.shadowOffset = CGSize(width: 0, height: -10)

        let backdrop = NSVisualEffectView(frame: shell.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.blendingMode = .behindWindow
        backdrop.material = .popover
        backdrop.state = .active
        backdrop.alphaValue = isDark ? 0.94 : 0.96
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 22
        backdrop.layer?.masksToBounds = true
        backdrop.layer?.borderWidth = 0.5
        backdrop.layer?.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.14 : 0.22).cgColor
        shell.addSubview(backdrop)
        return shell
    }

    private func labelTextColor(selected: Bool, isDark: Bool) -> NSColor {
        if isDark {
            return selected
                ? NSColor.white.withAlphaComponent(0.94)
                : NSColor.white.withAlphaComponent(0.52)
        }
        return selected
            ? NSColor.black.withAlphaComponent(0.90)
            : NSColor.black.withAlphaComponent(0.46)
    }

    private func applyLabelStyle(_ label: NSTextField, title: String, selected: Bool, isDark: Bool) {
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.stringValue = title
        label.font = .systemFont(ofSize: 11.5, weight: selected ? .semibold : .regular)
        label.textColor = labelTextColor(selected: selected, isDark: isDark)
    }

    private func applySelectionStyle(to thumbnailContainer: NSView?, selected: Bool) {
        thumbnailContainer?.layer?.shadowColor = NSColor.black.cgColor
        thumbnailContainer?.layer?.shadowOpacity = selected ? 0.42 : 0
        thumbnailContainer?.layer?.shadowRadius = selected ? 10 : 0
        thumbnailContainer?.layer?.shadowOffset = CGSize(width: 0, height: -2)
    }

    private func computeLayout(for windows: [WindowInfo], in screen: CGRect) -> AltTabLayout {
        let count = max(windows.count, 1)
        let padding = max(18, min(32, screen.width * 0.025))
        let gap = max(12, min(20, screen.width * 0.014))
        let labelHeight = max(18, min(24, screen.height * 0.024))
        let labelGap: CGFloat = 8
        let outerMargin = max(52, min(110, screen.width * 0.06))
        let maxPanelW = max(320, min(screen.width - outerMargin * 2, screen.width * 0.86))
        let maxPanelH = max(240, screen.height * 0.72)
        let availableW = max(1, maxPanelW - padding * 2)
        let availableH = max(1, maxPanelH - padding * 2)
        let aspect: CGFloat = 1.6
        let minThumbW = max(150, min(220, screen.width * 0.14))
        let maxThumbW = max(320, min(460, screen.width * 0.34))

        var bestCols = 1
        var bestRows = count
        var bestThumbW: CGFloat = 0
        var bestScore: CGFloat = -1

        for cols in 1...count {
            let rows = Int(ceil(Double(count) / Double(cols)))
            let rowChrome = CGFloat(rows) * (labelHeight + labelGap)
            let wByCols = (availableW - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let hByRows = (availableH - gap * CGFloat(rows - 1) - rowChrome) / CGFloat(rows)
            let thumbW = min(maxThumbW, wByCols, hByRows * aspect)
            guard thumbW >= minThumbW else { continue }
            let emptySlots = cols * rows - count
            let score = thumbW * (thumbW / aspect) - CGFloat(emptySlots) * thumbW * 0.22
            if score > bestScore {
                bestScore = score; bestThumbW = thumbW; bestCols = cols; bestRows = rows
            }
        }

        if bestThumbW < minThumbW {
            bestCols = max(1, Int((availableW + gap) / (minThumbW + gap)))
            bestRows = Int(ceil(Double(count) / Double(bestCols)))
            let wByCols = (availableW - gap * CGFloat(bestCols - 1)) / CGFloat(bestCols)
            bestThumbW = max(minThumbW, min(maxThumbW, wByCols))
        }

        let thumbH = bestThumbW / aspect
        let cellH = thumbH + labelGap + labelHeight
        var maxRowW: CGFloat = 0
        for row in 0..<bestRows {
            let itemsInRow = min(bestCols, count - row * bestCols)
            let rowW = CGFloat(itemsInRow) * bestThumbW + CGFloat(max(0, itemsInRow - 1)) * gap
            maxRowW = max(maxRowW, rowW)
        }
        let contentW = maxRowW + padding * 2
        let contentH = CGFloat(bestRows) * cellH + CGFloat(bestRows - 1) * gap + padding * 2
        let panelW = min(contentW, maxPanelW)
        let panelH = min(contentH, maxPanelH)

        return AltTabLayout(
            columns: bestCols,
            thumbnailSize: CGSize(width: bestThumbW.rounded(.down), height: thumbH.rounded(.down)),
            panelSize: CGSize(width: panelW.rounded(.up), height: panelH.rounded(.up)),
            contentSize: CGSize(width: max(contentW, panelW).rounded(.up), height: max(contentH, panelH).rounded(.up)),
            needsScroll: contentH > maxPanelH,
            padding: padding,
            gap: gap,
            labelHeight: labelHeight,
            labelGap: labelGap
        )
    }

    private func preferredScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    }

    private func buildGrid(in cv: NSView, layout: AltTabLayout, isDark: Bool) {
        thumbnailViews.forEach { $0.removeFromSuperview() }; labelViews.forEach { $0.removeFromSuperview() }
        thumbnailViews.removeAll(); thumbnailViewsByWindowID.removeAll(); labelViews.removeAll(); tileViews.removeAll()

        let thumbW = layout.thumbnailSize.width
        let thumbH = layout.thumbnailSize.height
        let cellW = thumbW + layout.gap
        let cellH = thumbH + layout.labelGap + layout.labelHeight

        for (i, win) in windows.enumerated() {
            let col = i % layout.columns
            let row = i / layout.columns
            let itemsInRow = min(layout.columns, windows.count - row * layout.columns)
            let rowWidth = CGFloat(itemsInRow) * thumbW + CGFloat(max(0, itemsInRow - 1)) * layout.gap
            let rowStartX = layout.padding + (cv.bounds.width - layout.padding * 2 - rowWidth) / 2
            let slotX = rowStartX + CGFloat(col) * cellW
            let baseY = cv.bounds.height - layout.padding - CGFloat(row + 1) * cellH - CGFloat(row) * layout.gap

            let cell = ThumbnailTileView(frame: NSRect(x: slotX, y: baseY, width: thumbW, height: cellH))
            cell.index = i
            cell.onClick = { [weak self] index in
                guard let self = self, index < self.windows.count else { return }
                self.selectedIndex = index
                self.updateSelection()
                self.activateSelectedAndHide(keepOptionReleaseFromReactivating: true)
            }
            cv.addSubview(cell); tileViews.append(cell)

            let container = NSView(frame: NSRect(x: 0, y: layout.labelHeight + layout.labelGap, width: thumbW, height: thumbH))
            container.wantsLayer = true
            container.layer?.cornerRadius = 10
            container.layer?.masksToBounds = true
            container.layer?.backgroundColor = NSColor.clear.cgColor
            applySelectionStyle(to: container, selected: i == selectedIndex)

            let iv = NSImageView(frame: container.bounds)
            iv.imageAlignment = .alignCenter
            iv.imageScaling = .scaleProportionallyDown

            if let cached = ThumbnailCache.shared.get(win.windowID) {
                iv.image = cached
            } else if let icon = appIcon(for: win) {
                icon.size = NSSize(width: thumbW * 0.5, height: thumbW * 0.5)
                iv.image = icon
            }

            container.addSubview(iv); cell.addSubview(container)
            thumbnailViews.append(iv)
            thumbnailViewsByWindowID[win.windowID] = iv

            let title = win.title.isEmpty ? win.appName : "\(win.appName) — \(win.title)"
            let lbl = NSTextField(labelWithString: "")
            lbl.frame = NSRect(x: 0, y: 0, width: thumbW, height: layout.labelHeight)
            lbl.isBezeled = false
            lbl.drawsBackground = false
            lbl.isEditable = false
            lbl.isSelectable = false
            applyLabelStyle(lbl, title: title, selected: i == selectedIndex, isDark: isDark)
            cell.addSubview(lbl); labelViews.append(lbl)
        }
    }

    private func appIcon(for window: WindowInfo) -> NSImage? {
        guard let app = NSRunningApplication(processIdentifier: window.pid), let bundleURL = app.bundleURL else { return nil }
        return NSWorkspace.shared.icon(forFile: bundleURL.path)
    }

    // MARK: - Thumbnail Capture

    private func captureThumbnails(thumbW: CGFloat, thumbH: CGFloat) {
        captureTask?.cancel()
        // Main-actor task: `windows` and `isShowing` are main-thread state. Only the
        // screenshot work itself runs off the main thread.
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                await self.capture(self.windows, from: content, thumbW: thumbW, thumbH: thumbH, onlyStale: true)
            } catch { print("Thumbnail error: \(error)") }
        }
    }

    /// Live preview while the switcher is open: the selected window refreshes about 3x/sec
    /// (so a playing video visibly moves), every other window about once per 1.25 s.
    /// The first pass belongs to `captureThumbnails`, so this waits one tick before starting.
    private func startBackgroundRefresh(thumbW: CGFloat, thumbH: CGFloat) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, self.isShowing, !Task.isCancelled else { return }
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { continue }
                tick += 1
                if tick % 4 == 0 {
                    await self.capture(self.windows, from: content, thumbW: thumbW, thumbH: thumbH, onlyStale: false)
                } else if self.selectedIndex < self.windows.count {
                    await self.capture([self.windows[self.selectedIndex]], from: content, thumbW: thumbW, thumbH: thumbH, onlyStale: false)
                }
            }
        }
    }

    /// Captures `wins` in order, resolving every SCWindow from one shared enumeration
    /// (enumerating per window was the dominant cost of each refresh pass).
    @MainActor
    private func capture(_ wins: [WindowInfo], from content: SCShareableContent,
                         thumbW: CGFloat, thumbH: CGFloat, onlyStale: Bool) async {
        let scWindows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        for win in wins {
            guard !Task.isCancelled, isShowing else { return }
            if onlyStale, ThumbnailCache.shared.isFresh(win.windowID) { continue }
            guard let scWin = scWindows[win.windowID] else { continue }
            await captureScreenshot(scWin, windowID: win.windowID, thumbW: thumbW, thumbH: thumbH)
        }
    }

    private func captureScreenshot(_ scWindow: SCWindow, windowID: CGWindowID, thumbW: CGFloat, thumbH: CGFloat) async {
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return }
            if let shot = await captureScreenshotOnce(scWindow, thumbW: thumbW, thumbH: thumbH),
               !shot.mostlyBlack || attempt == 1 {
                ThumbnailCache.shared.set(windowID, image: shot.image)
                DispatchQueue.main.async { [weak self] in self?.updateThumbnail(windowID: windowID, image: shot.image) }
                return
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }
    }

    private func captureScreenshotOnce(_ scWindow: SCWindow, thumbW: CGFloat, thumbH: CGFloat) async -> (image: NSImage, mostlyBlack: Bool)? {
        do {
            let config = SCStreamConfiguration()
            let windowSize = scWindow.frame.size
            let scale = min(2, max(0.25, min((thumbW * 2) / max(windowSize.width, 1), (thumbH * 2) / max(windowSize.height, 1))))
            config.width = max(1, Int(windowSize.width * scale))
            config.height = max(1, Int(windowSize.height * scale))
            config.showsCursor = false
            if #available(macOS 14.0, *) {
                config.captureResolution = .best
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            // Work on the CGImage directly: the old path re-encoded every capture as TIFF
            // just to sample 64 pixels.
            let trimmed = croppedToVisibleContent(cgImage)
            let image = NSImage(cgImage: trimmed, size: NSSize(width: trimmed.width, height: trimmed.height))
            return (image, isMostlyBlack(trimmed))
        } catch {
            return nil
        }
    }

    /// Trims uniform dark/empty margins so aspect-fit centers visible window content, not capture padding.
    private func croppedToVisibleContent(_ cgImage: CGImage) -> CGImage {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        guard width > 4, height > 4 else { return cgImage }

        let step = max(1, min(width, height) / 56)
        var minX = width, maxX = 0, minY = height, maxY = 0

        for y in stride(from: 0, to: height, by: step) {
            for x in stride(from: 0, to: width, by: step) {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
                guard alpha > 0.04 else { continue }
                guard red > 0.055 || green > 0.055 || blue > 0.055 else { continue }

                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }

        guard maxX > minX, maxY > minY else { return cgImage }

        let pad = max(2, min(width, height) / 72)
        let cropX = max(0, minX - pad)
        let cropY = max(0, minY - pad)
        let cropW = min(width - cropX, maxX - minX + 1 + pad * 2)
        let cropH = min(height - cropY, maxY - minY + 1 + pad * 2)
        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)

        return cgImage.cropping(to: cropRect) ?? cgImage
    }

    private func isMostlyBlack(_ cgImage: CGImage) -> Bool {
        let bitmap = NSBitmapImageRep(cgImage: cgImage)

        let sampleSize = 8
        let width = max(1, bitmap.pixelsWide)
        let height = max(1, bitmap.pixelsHigh)
        var darkSamples = 0
        var totalSamples = 0

        for row in 0..<sampleSize {
            for col in 0..<sampleSize {
                let x = col * max(0, width - 1) / max(1, sampleSize - 1)
                let y = row * max(0, height - 1) / max(1, sampleSize - 1)
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                totalSamples += 1
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
                if alpha > 0.05, red < 0.08, green < 0.08, blue < 0.08 {
                    darkSamples += 1
                }
            }
        }

        guard totalSamples > 0 else { return false }
        return Double(darkSamples) / Double(totalSamples) > 0.82
    }

    func getVisibleApps() -> [String] {
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let name = app.localizedName, !name.isEmpty else { return nil }
            return name
        }.sorted()
    }

    private func updateSelection() {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        for (i, v) in thumbnailViews.enumerated() {
            applySelectionStyle(to: v.superview, selected: i == selectedIndex)
        }
        for (i, l) in labelViews.enumerated() {
            applyLabelStyle(l, title: l.stringValue, selected: i == selectedIndex, isDark: isDark)
        }
        scrollSelectedTileIntoView()
    }

    private func scrollSelectedTileIntoView() {
        guard selectedIndex < thumbnailViews.count,
              let tile = thumbnailViews[selectedIndex].superview else { return }
        tile.scrollToVisible(tile.bounds.insetBy(dx: -12, dy: -12))
    }

    private func activateSelectedAndHide(keepOptionReleaseFromReactivating: Bool = false) {
        if selectedIndex < windows.count { activateWindow(windows[selectedIndex]) }
        if keepOptionReleaseFromReactivating { optionKeyHeld = false }
        hideAltTab()
    }

    private func closeSelectedWindow() {
        guard selectedIndex < windows.count else { return }
        let window = windows[selectedIndex]
        let closedIndex = selectedIndex

        if optimisticallyClosingWindowIDs.contains(window.windowID) { return }

        guard requestWindowClose(window) else {
            NSSound.beep()
            return
        }

        optimisticallyClosingWindowIDs.insert(window.windowID)
        optimisticallyRemoveWindow(at: closedIndex, windowID: window.windowID)
        if isShowing {
            dismissSwitcherOnOptionRelease = true
            optionKeyHeld = isOptionPhysicallyDown
        }
        confirmWindowClosed(window, closedAtIndex: closedIndex)
    }

    private func optimisticallyRemoveWindow(at index: Int, windowID: CGWindowID) {
        guard index < windows.count, windows[index].windowID == windowID else { return }
        windows.remove(at: index)

        guard !windows.isEmpty else {
            hideAltTab(keepPendingCloseTracking: true)
            return
        }

        selectedIndex = min(index, windows.count - 1)
        renderPanel(restartCapture: false, animated: true)
    }

    private func confirmWindowClosed(_ window: WindowInfo, closedAtIndex: Int, attemptsRemaining: Int = 40) {
        guard optimisticallyClosingWindowIDs.contains(window.windowID) else { return }

        if !isWindowStillVisible(window.windowID) {
            optimisticallyClosingWindowIDs.remove(window.windowID)
            if isShowing {
                reconcileWindowsAfterConfirmedClose()
            }
            return
        }

        guard attemptsRemaining > 0 else {
            optimisticallyClosingWindowIDs.remove(window.windowID)
            rollbackFailedClose(window: window, closedAtIndex: closedAtIndex)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.confirmWindowClosed(window, closedAtIndex: closedAtIndex, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    private func reconcileWindowsAfterConfirmedClose() {
        let fresh = getWindows()
        guard !fresh.isEmpty else {
            hideAltTab()
            return
        }

        let preferredID = selectedIndex < windows.count ? windows[selectedIndex].windowID : nil
        let freshIDs = Set(fresh.map(\.windowID))
        let localIDs = Set(windows.map(\.windowID))

        guard freshIDs != localIDs else { return }

        windows = fresh
        if let preferredID, let idx = windows.firstIndex(where: { $0.windowID == preferredID }) {
            selectedIndex = idx
        } else {
            selectedIndex = min(selectedIndex, windows.count - 1)
        }
        renderPanel(restartCapture: false, animated: false)
    }

    private func rollbackFailedClose(window: WindowInfo, closedAtIndex: Int) {
        guard isWindowStillVisible(window.windowID) else { return }

        let wasHidden = !isShowing
        windows = getWindows()

        guard !windows.isEmpty else {
            hideAltTab()
            return
        }

        guard let restoredIndex = windows.firstIndex(where: { $0.windowID == window.windowID }) else {
            NSSound.beep()
            return
        }

        selectedIndex = restoredIndex
        if wasHidden {
            isShowing = true
        }
        NSSound.beep()
        renderPanel(restartCapture: true, animated: true)
        altTabPanel?.orderFrontRegardless()
    }

    private func handleSwitcherMouseDown(at screenPoint: CGPoint) -> Bool {
        if Thread.isMainThread {
            return activateTile(at: NSEvent.mouseLocation) || activateTile(at: screenPoint)
        }

        var handled = false
        DispatchQueue.main.sync { handled = activateTile(at: NSEvent.mouseLocation) || activateTile(at: screenPoint) }
        return handled
    }

    private func handleSwitcherMouseMoved(at screenPoint: CGPoint) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let appKitPoint = NSEvent.mouseLocation
            guard self.shouldAllowMouseSelection(at: appKitPoint),
                  let tile = self.tile(at: appKitPoint),
                  tile.index < self.windows.count,
                  tile.index != self.selectedIndex else { return }
            self.selectedIndex = tile.index
            self.updateSelection()
        }
    }

    private func shouldAllowMouseSelection(at point: CGPoint) -> Bool {
        if mouseSelectionEnabled { return true }
        guard let initialMouseLocation else {
            mouseSelectionEnabled = true
            return true
        }
        let dx = point.x - initialMouseLocation.x
        let dy = point.y - initialMouseLocation.y
        if hypot(dx, dy) > 16 {
            mouseSelectionEnabled = true
        }
        return mouseSelectionEnabled
    }

    private func activateTile(at screenPoint: CGPoint) -> Bool {
        if let tile = tile(at: screenPoint) {
            return activate(tile)
        }
        guard let primaryFrame = NSScreen.screens.first?.frame else { return false }
        let flippedPoint = CGPoint(x: screenPoint.x, y: primaryFrame.maxY - screenPoint.y)
        guard let tile = tile(at: flippedPoint) else { return false }
        return activate(tile)
    }

    private func tile(at screenPoint: CGPoint) -> ThumbnailTileView? {
        guard isShowing,
              let panel = altTabPanel,
              panel.frame.contains(screenPoint) else { return nil }

        return tileViews.first { tile in
            let windowRect = tile.convert(tile.bounds, to: nil)
            let screenRect = panel.convertToScreen(windowRect)
            return screenRect.insetBy(dx: -3, dy: -3).contains(screenPoint)
        }
    }

    private func activate(_ tile: ThumbnailTileView) -> Bool {
        guard tile.index < windows.count else { return false }
        selectedIndex = tile.index
        updateSelection()
        activateSelectedAndHide(keepOptionReleaseFromReactivating: true)
        return true
    }

    func hideAltTab(keepPendingCloseTracking: Bool = false) {
        isShowing = false; captureTask?.cancel(); captureTask = nil
        refreshTask?.cancel(); refreshTask = nil
        spaceChangeWorkItem?.cancel(); spaceChangeWorkItem = nil
        spaceChangePreviousWindowIDs.removeAll()
        dismissSwitcherOnOptionRelease = false
        if !keepPendingCloseTracking {
            optimisticallyClosingWindowIDs.removeAll()
        }
        altTabPanel?.orderOut(nil); altTabPanel = nil
        thumbnailViews.removeAll(); thumbnailViewsByWindowID.removeAll(); labelViews.removeAll(); tileViews.removeAll()
        // Thumbnails are large; don't keep them resident while the switcher sits unused.
        cacheEvictionWorkItem?.cancel()
        let eviction = DispatchWorkItem { ThumbnailCache.shared.removeAll() }
        cacheEvictionWorkItem = eviction
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: eviction)
    }

    private func activateWindow(_ window: WindowInfo) {
        let app = NSRunningApplication(processIdentifier: window.pid)
        guard let axWindow = axWindow(for: window) else {
            app?.activate(options: .activateIgnoringOtherApps)
            return
        }
        // Raise the specific window first (makes it frontmost in app's window stack),
        // then set focused window, then activate. This order ensures the app comes to
        // front showing the already-raised window rather than its own most-recent choice.
        let axApp = AXUIElementCreateApplication(window.pid)
        AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, axWindow)
        app?.activate(options: .activateIgnoringOtherApps)
    }

    private func requestWindowClose(_ window: WindowInfo) -> Bool {
        guard let axWindow = axWindow(for: window) else { return false }
        var closeButtonValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXCloseButtonAttribute as CFString, &closeButtonValue) == .success,
              let closeButtonValue,
              CFGetTypeID(closeButtonValue) == AXUIElementGetTypeID() else { return false }
        let closeButton = closeButtonValue as! AXUIElement
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
    }

    private func isWindowStillVisible(_ windowID: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return list.contains { info in
            (info[kCGWindowNumber as String] as? CGWindowID) == windowID
        }
    }

    private func axWindow(for window: WindowInfo) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement] else { return nil }

        for axWindow in axWindows {
            var numberValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, "AXWindowNumber" as CFString, &numberValue) == .success,
               let number = numberValue as? NSNumber,
               number.uint32Value == window.windowID {
                return axWindow
            }
        }

        // Mail, Notes, and other document apps often omit AXWindowNumber.
        // AXPosition is already in kCGWindowBounds space (menu-bar display, top-left, Y down).
        // Minimized windows keep a stale frame, so they are left out of the fallbacks.
        let candidates = axWindows.filter { !isMinimized($0) }

        if let frameMatch = closestAxWindow(matching: window.bounds, in: candidates) {
            return frameMatch
        }

        if !window.title.isEmpty {
            let titleMatches = candidates.filter { axWindow in
                var titleValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleValue) == .success,
                      let title = titleValue as? String else { return false }
                return title == window.title
            }
            if titleMatches.count == 1 { return titleMatches[0] }
        }

        return nil
    }

    private func closestAxWindow(matching cgBounds: CGRect, in axWindows: [AXUIElement]) -> AXUIElement? {
        let tolerance: CGFloat = 28
        // Cascaded windows sit about a title-bar apart. If two candidates are
        // nearly equidistant, guessing raises the wrong one.
        let ambiguityGap: CGFloat = 12
        var ranked: [(window: AXUIElement, distance: CGFloat)] = []
        for axWindow in axWindows {
            guard let frame = axFrame(for: axWindow), framesLikelyMatch(frame, cgBounds, tolerance: tolerance) else { continue }
            ranked.append((axWindow, frameDistance(frame, cgBounds)))
        }
        ranked.sort { $0.distance < $1.distance }
        guard let best = ranked.first else { return nil }
        if ranked.count > 1, ranked[1].distance - best.distance < ambiguityGap {
            return nil
        }
        return best.window
    }

    private func isMinimized(_ axWindow: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXMinimizedAttribute as CFString, &value) == .success,
              let flag = value as? NSNumber else { return false }
        return flag.boolValue
    }

    private func axFrame(for axWindow: AXUIElement) -> CGRect? {
        guard let positionValue = axValue(axWindow, kAXPositionAttribute),
              let sizeValue = axValue(axWindow, kAXSizeAttribute),
              AXValueGetType(positionValue) == .cgPoint,
              AXValueGetType(sizeValue) == .cgSize else { return nil }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }

        return CGRect(origin: position, size: size)
    }

    private func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        return (raw as! AXValue)
    }

    private func framesLikelyMatch(_ axFrame: CGRect, _ cgFrame: CGRect, tolerance: CGFloat) -> Bool {
        let originMatches = abs(axFrame.minX - cgFrame.minX) <= tolerance && abs(axFrame.minY - cgFrame.minY) <= tolerance
        let sizeMatches = abs(axFrame.width - cgFrame.width) <= tolerance && abs(axFrame.height - cgFrame.height) <= tolerance
        return originMatches && sizeMatches
    }

    private func frameDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let lhsCenter = CGPoint(x: lhs.midX, y: lhs.midY)
        let rhsCenter = CGPoint(x: rhs.midX, y: rhs.midY)
        return hypot(lhsCenter.x - rhsCenter.x, lhsCenter.y - rhsCenter.y)
    }

    @objc private func screenParametersChanged() {
        guard isShowing else { return }
        DispatchQueue.main.async { [weak self] in self?.renderPanel(restartCapture: false) }
    }

    // On Space change: drop option state and hide during the animation, then rebuild
    // on the new desktop only if Option is still physically held.
    @objc private func activeSpaceChanged() {
        guard isShowing else { return }
        spaceChangeWorkItem?.cancel()
        spaceChangePreviousWindowIDs = Set(windows.map(\.windowID))
        optionKeyHeld = false
        dismissSwitcherOnOptionRelease = false
        isShowing = false
        captureTask?.cancel(); captureTask = nil
        refreshTask?.cancel(); refreshTask = nil
        altTabPanel?.orderOut(nil); altTabPanel = nil
        thumbnailViews.removeAll(); thumbnailViewsByWindowID.removeAll()
        labelViews.removeAll(); tileViews.removeAll()

        DispatchQueue.main.async { [weak self] in
            self?.finishSpaceChangeIfOptionStillHeld(attempt: 0)
        }
    }

    private func scheduleSpaceChangeRetry(attempt: Int) {
        guard attempt < 2 else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.finishSpaceChangeIfOptionStillHeld(attempt: attempt + 1)
        }
        spaceChangeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.04 : 0.07), execute: item)
    }

    private func finishSpaceChangeIfOptionStillHeld(attempt: Int = 0) {
        spaceChangeWorkItem = nil
        guard isOptionPhysicallyDown else {
            optionKeyHeld = false
            return
        }
        let fresh = getWindows()
        let freshIDs = Set(fresh.map(\.windowID))
        if fresh.isEmpty {
            if attempt < 2 { scheduleSpaceChangeRetry(attempt: attempt) }
            return
        }
        if freshIDs == spaceChangePreviousWindowIDs {
            if attempt < 2 { scheduleSpaceChangeRetry(attempt: attempt) }
            return
        }
        windows = fresh
        optionKeyHeld = true
        selectedIndex = 0
        isShowing = true
        renderPanel(restartCapture: false)
        if SwitchboardPermissions.hasScreenRecording {
            let screen = preferredScreen()?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            let layout = computeLayout(for: windows, in: screen)
            captureThumbnails(thumbW: layout.thumbnailSize.width, thumbH: layout.thumbnailSize.height)
            startBackgroundRefresh(thumbW: layout.thumbnailSize.width, thumbH: layout.thumbnailSize.height)
        }
    }

    // MARK: - Window Enumeration (ALL windows, no dedup)

    static func isWindowOwnerExcluded(ownerName: String, bundleIdentifier: String?, excludedAppNames: Set<String>) -> Bool {
        // Built-in helper exclusion must not depend on saved names or the driver's display name.
        bundleIdentifier == "com.trycua.driver" || excludedAppNames.contains(ownerName)
    }

    private func getWindows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var result: [WindowInfo] = []
        var bundleIDsByPID: [pid_t: String?] = [:]
        let excluded = AltTabSettings.shared.excludedAppNames
        for d in list {
            guard let wid = d[kCGWindowNumber as String] as? CGWindowID,
                  let bd = d[kCGWindowBounds as String] as? [String: CGFloat],
                  let al = d[kCGWindowAlpha as String] as? Double,
                  let ly = d[kCGWindowLayer as String] as? Int,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t,
                  let own = d[kCGWindowOwnerName as String] as? String else { continue }
            // Real switchable windows sit at layer 0; negative layers are desktop/wallpaper/widget
            // surfaces that transiently leak in during Space swipes and appear as ghost tiles.
            guard al > 0.01, ly >= 0, ly <= 2 else { continue }
            let b = CGRect(x: bd["X"] ?? 0, y: bd["Y"] ?? 0, width: bd["Width"] ?? 0, height: bd["Height"] ?? 0)
            guard b.width > 50, b.height > 50 else { continue }
            let bundleIdentifier: String?
            if let cached = bundleIDsByPID[pid] {
                bundleIdentifier = cached
            } else {
                bundleIdentifier = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                bundleIDsByPID[pid] = bundleIdentifier
            }
            guard !Self.isWindowOwnerExcluded(ownerName: own, bundleIdentifier: bundleIdentifier, excludedAppNames: excluded) else { continue }
            // NO dedup — show ALL windows, even same app
            result.append(WindowInfo(windowID: wid, title: d[kCGWindowName as String] as? String ?? "", appName: own, bounds: b, pid: pid))
        }
        // CGWindowList already returns windows in Z-order (frontmost first).
        // Preserving that order makes the switcher's index 0 = current window,
        // index 1 = most recently used — the standard Alt-Tab behaviour.
        return result
    }
}

extension AltTabManager {
    func updateThumbnail(windowID: CGWindowID, image: NSImage) {
        guard isShowing, let thumbnailView = thumbnailViewsByWindowID[windowID] else { return }
        thumbnailView.image = image
    }
}

private class ThumbnailTileView: NSView {
    var index = 0
    var onClick: ((Int) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(index)
    }
}

private class ScreenRecordingProbeHandler: NSObject, SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {}
}