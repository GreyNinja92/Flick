import Carbon.HIToolbox

/// A keyboard shortcut that works in every app. Unlike watching the keyboard, this needs no permission.
@MainActor
final class GlobalShortcut {
    static let signature: OSType = 0x464C_434B // "FLCK"

    private let action: () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Takes a virtual key code and Carbon modifiers. Returns nil if macOS won't register the shortcut.
    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, _, context in
                let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context!).takeUnretainedValue()
                MainActor.assumeIsolated { shortcut.action() }
                return noErr
            }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr,
            RegisterEventHotKey(
                UInt32(keyCode), UInt32(modifiers), EventHotKeyID(signature: Self.signature, id: 1),
                GetEventDispatcherTarget(), 0, &hotKey) == noErr
        else { return nil }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
