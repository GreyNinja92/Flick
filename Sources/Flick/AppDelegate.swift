import AppKit
import Carbon.HIToolbox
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
    private let updates = UpdateChecker()
    private var statusItem: NSStatusItem!
    private var panel: RemotePanel!
    private var closedAt = Date.distantPast
    private var keyMonitor: Any?
    private var shortcut: GlobalShortcut?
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
            button.action = #selector(iconClicked)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        panel = RemotePanel(
            contentRect: NSRect(origin: .zero, size: RemoteView.size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = NSHostingView(rootView: RemoteView(model: model, updates: updates))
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

        // Window managers such as Magnet use Control-Option on its own.
        shortcut = GlobalShortcut(keyCode: kVK_ANSI_R, modifiers: controlKey | optionKey | cmdKey) { [weak self] in
            self?.logger.notice("Shortcut pressed")
            self?.togglePanel()
        }
        logger.notice("Shortcut \(self.shortcut == nil ? "unavailable" : "registered", privacy: .public)")
        if shortcut != nil { statusItem.button?.toolTip = "Flick (⌃⌥⌘R)" }

        model.start()
        updates.schedule()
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

    @objc private func iconClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            panel.close()
            // An attached menu opens under the icon, but would also take over left clicks, so detach it again.
            statusItem.menu = makeMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePanel()
        }
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Open Flick", action: #selector(openFromMenu), keyEquivalent: "")
        open.target = self
        if shortcut != nil {
            open.keyEquivalent = "r"
            open.keyEquivalentModifierMask = [.control, .option, .command]
        }
        menu.addItem(.separator())
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleOpensAtLogin), keyEquivalent: "")
        login.target = self
        login.state = model.opensAtLogin ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Version \(updates.current)", action: nil, keyEquivalent: "")
        let update = menu.addItem(
            withTitle: updates.available.map { "Get Flick \($0)…" } ?? "Check for Updates…",
            action: #selector(updateFromMenu), keyEquivalent: "")
        update.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Flick", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        return menu
    }

    /// Waits for the menu to finish closing, which would otherwise take the panel's focus.
    @objc private func openFromMenu() { DispatchQueue.main.async { self.showPanel() } }

    @objc private func toggleOpensAtLogin() { model.opensAtLogin.toggle() }

    @objc private func updateFromMenu() {
        if updates.available != nil { return updates.openDownloadPage() }
        Task {
            let alert = NSAlert()
            do {
                try await updates.check()
                if let version = updates.available {
                    alert.messageText = "Flick \(version) is available"
                    alert.informativeText = "You have version \(updates.current)."
                    alert.addButton(withTitle: "Download…")
                    alert.addButton(withTitle: "Later")
                } else {
                    alert.messageText = "Flick is up to date"
                    alert.informativeText = "Version \(updates.current) is the latest."
                }
            } catch {
                alert.messageText = "Couldn’t check for updates"
                alert.informativeText = "Check your internet connection and try again."
            }
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn, updates.available != nil { updates.openDownloadPage() }
        }
    }

    private func togglePanel() {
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
        if !panel.isKeyWindow { logger.notice("Panel opened without keyboard focus") }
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
