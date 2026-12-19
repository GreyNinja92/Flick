import AppKit
import OSLog
import RemoteCore
import SwiftUI

/// Accepts keyboard input without making the app active, so the frontmost app stays put.
private final class RemotePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = RemoteModel()
    private var statusItem: NSStatusItem!
    private var panel: RemotePanel!
    private var closedAt = Date.distantPast
    private var keyMonitor: Any?
    private let logger = Logger(subsystem: "local.appletvremote", category: "panel")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            // The default size leaves this tall, narrow symbol tiny next to its neighbors.
            button.image = NSImage(systemSymbolName: "appletvremote.gen4.fill", accessibilityDescription: "Flick")?
                .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "Flick"
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: .leftMouseDown)
        }

        panel = RemotePanel(
            contentRect: NSRect(origin: .zero, size: RemoteView.size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = NSHostingView(rootView: RemoteView(model: model))
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = "Flick"

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            nonisolated(unsafe) let event = event // monitors run on the main thread
            let handled = MainActor.assumeIsolated { self?.handleKey(event) == true }
            return handled ? nil : event
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.macDidWake() }
        }

        model.start()
        // Show people where the remote lives until they've paired one.
        if !model.hasPaired {
            Task {
                // macOS places the menu bar icon a moment after launch.
                for _ in 0..<40 where iconFrame == nil { try? await Task.sleep(for: .milliseconds(50)) }
                showPanel()
            }
        }
    }

    /// Where the menu bar icon is on screen, or nil if it isn't showing (not placed yet, or out of room).
    private var iconFrame: NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let isInMenuBar = NSScreen.screens.contains {
            $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) && frame.midY > $0.frame.maxY - 60
        }
        return isInMenuBar ? frame : nil
    }

    /// Reopening the app from Finder or Spotlight shows the remote.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showPanel()
        return false
    }

    @objc private func togglePanel() {
        if panel.isVisible {
            panel.close()
        } else if Date().timeIntervalSince(closedAt) > 0.2 {
            // Otherwise this same click just closed the panel by taking its focus.
            showPanel()
        }
    }

    private func showPanel() {
        guard !panel.isVisible else { return }
        let size = panel.frame.size
        if let screen = (iconFrame == nil ? nil : statusItem.button?.window?.screen) ?? NSScreen.main {
            let visible = screen.visibleFrame
            // Without an icon to hang from, use the corner where it would be.
            let anchor = iconFrame ?? NSRect(x: visible.maxX, y: visible.maxY, width: 0, height: 0)
            var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height - 6)
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 6)
            panel.setFrameOrigin(origin)
            logger.notice("Panel opened at \(NSStringFromRect(self.panel.frame), privacy: .public), icon \(self.iconFrame.map(NSStringFromRect) ?? "hidden", privacy: .public), screen \(NSStringFromRect(visible), privacy: .public)")
        }
        panel.makeKeyAndOrderFront(nil)
        statusItem.button?.highlight(true)
        model.panelOpened()
    }

    func windowDidResignKey(_ notification: Notification) { panel.close() }

    func windowWillClose(_ notification: Notification) {
        closedAt = Date()
        logger.notice("Panel closed")
        statusItem.button?.highlight(false)
        model.panelClosed()
    }

    // MARK: Keyboard

    private func handleKey(_ event: NSEvent) -> Bool {
        guard panel.isKeyWindow else { return false }
        // ⌘1 to ⌘9 switch between Apple TVs.
        if event.modifierFlags.intersection([.command, .control, .option]) == .command,
            let digit = event.charactersIgnoringModifiers.flatMap({ Int($0) }), (1...9).contains(digit)
        {
            if event.type == .keyDown { model.select(number: digit) }
            return true
        }
        guard model.isConnected, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let isDown = event.type == .keyDown

        let repeating: RemoteButton? = switch event.specialKey {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        default:
            switch event.charactersIgnoringModifiers {
            case "+", "=": .volumeUp
            case "-": .volumeDown
            default: nil
            }
        }
        if let repeating {
            if isDown { model.tap(repeating) }
            return true
        }

        let held: RemoteButton? = switch event.specialKey {
        case .carriageReturn, .enter: .select
        case .delete, .backspace: .back
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case " ": .playPause
            case "h": .home
            default: nil
            }
        }
        guard let held else { return false }
        if !event.isARepeat { isDown ? model.press(held) : model.release(held) }
        return true
    }
}
