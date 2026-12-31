import Cocoa

/// Bottom-center notification pill: listening / transcribing indicator and short error messages.
final class DictationOverlay {
    private enum Mode { case listening, transcribing }
    private enum Presentation { case icon(Mode), message(String) }

    private var panel: NSPanel?
    private var effectView: NSVisualEffectView?
    private var iconView: NSImageView?
    private var label: NSTextField?
    private var dot: NSView?
    private var flashTimer: Timer?
    private var presentation: Presentation?
    private var observers: [NSObjectProtocol] = []

    private let dotSize: CGFloat = 8
    private let iconSize: CGFloat = 17
    private let gap: CGFloat = 7
    private let pillW: CGFloat = 54
    private let pillH: CGFloat = 38
    private let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    init() {
        let remount: (Notification) -> Void = { [weak self] _ in self?.remountIfNeeded() }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: remount))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: remount))
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func showListening() { show(.listening) }
    func showTranscribing() { show(.transcribing) }

    func flash(_ text: String) {
        DispatchQueue.main.async { [self] in
            self.present(.message(text))
            let timer = Timer(timeInterval: 2.0, repeats: false) { [weak self] _ in self?.hide() }
            RunLoop.main.add(timer, forMode: .common)
            self.flashTimer = timer
        }
    }

    func hide() {
        DispatchQueue.main.async { [self] in
            self.flashTimer?.invalidate()
            self.flashTimer = nil
            self.presentation = nil
            self.discardPanel()
        }
    }

    private func show(_ mode: Mode) {
        DispatchQueue.main.async { [self] in
            self.present(.icon(mode))
        }
    }

    /// A panel kept for the life of a menu-bar app stops appearing: NSPanel hides
    /// on deactivate, and an ordered-out window's layers are purged after sleep.
    /// Build a new one whenever the indicator should be on screen.
    private func present(_ presentation: Presentation, keepFlashTimer: Bool = false) {
        if !keepFlashTimer {
            flashTimer?.invalidate()
            flashTimer = nil
        }
        self.presentation = presentation
        discardPanel()
        let p = makePanel()
        panel = p
        switch presentation {
        case .icon(let mode): layoutIcon(mode)
        case .message(let text): layoutMessage(text)
        }
        p.orderFrontRegardless()
        p.display()
    }

    private func remountIfNeeded() {
        guard let presentation else { return }
        present(presentation, keepFlashTimer: true)
    }

    private func discardPanel() {
        panel?.orderOut(nil)
        panel = nil
        effectView = nil
        iconView = nil
        label = nil
        dot = nil
    }

    private func layoutIcon(_ mode: Mode) {
        guard let p = panel, let effect = effectView, let dot, let iconView, let label else { return }

        label.isHidden = true
        iconView.isHidden = false
        dot.isHidden = false

        let symbol = mode == .listening ? "mic.fill" : "text.word.spacing"
        let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = .labelColor
        iconView.needsDisplay = true
        dot.layer?.backgroundColor = (mode == .listening ? NSColor.systemRed : NSColor.systemYellow).cgColor
        dot.needsDisplay = true

        placePill(width: pillW, height: pillH, on: p, effect: effect)

        let contentW = dotSize + gap + iconSize
        let startX = (pillW - contentW) / 2
        let midY = pillH / 2
        dot.frame = NSRect(x: startX, y: midY - dotSize / 2, width: dotSize, height: dotSize)
        iconView.frame = NSRect(x: startX + dotSize + gap, y: midY - iconSize / 2, width: iconSize, height: iconSize)
    }

    private func layoutMessage(_ text: String) {
        guard let p = panel, let effect = effectView, let dot, let iconView, let label else { return }

        iconView.isHidden = true
        dot.isHidden = true
        label.isHidden = false
        label.stringValue = text
        label.font = font
        label.textColor = .secondaryLabelColor

        let visible = overlayVisibleFrame()
        let maxW = min(320, visible.width * 0.72)
        let textW = min(maxW, ceil((text as NSString).size(withAttributes: [.font: font]).width) + 6)
        let width = max(pillW, textW + 28)
        let height = pillH

        placePill(width: width, height: height, on: p, effect: effect)
        label.frame = NSRect(x: 14, y: (height - 16) / 2, width: width - 28, height: 16)
    }

    private func placePill(width: CGFloat, height: CGFloat, on p: NSPanel, effect: NSVisualEffectView) {
        let visible = overlayVisibleFrame()
        let frame = NSRect(x: visible.midX - width / 2, y: visible.minY + 32, width: width, height: height)
        p.setFrame(frame, display: true)
        effect.frame = NSRect(origin: .zero, size: frame.size)
        effect.layer?.cornerRadius = height / 2
    }

    private func overlayVisibleFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        return screen?.visibleFrame ?? .zero
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.appearance = NSApp.effectiveAppearance
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true

        let effect = NSVisualEffectView(frame: .zero)
        effect.autoresizingMask = [.width, .height]
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        effectView = effect

        let dotView = NSView(frame: .zero)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = dotSize / 2
        effect.addSubview(dotView)
        dot = dotView

        let icon = NSImageView(frame: .zero)
        icon.imageScaling = .scaleProportionallyDown
        effect.addSubview(icon)
        iconView = icon

        let lbl = NSTextField(labelWithString: "")
        lbl.isBezeled = false
        lbl.drawsBackground = false
        lbl.isEditable = false
        lbl.alignment = .center
        lbl.lineBreakMode = .byTruncatingTail
        lbl.isHidden = true
        effect.addSubview(lbl)
        label = lbl

        p.contentView = effect
        return p
    }
}
