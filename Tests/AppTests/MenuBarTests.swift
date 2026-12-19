import Carbon.HIToolbox
import XCTest
@testable import Flick

@MainActor
final class MenuBarTests: XCTestCase {
    func testShortcutRunsItsActionUntilReleased() throws {
        var presses = 0
        // An unlikely combination, so it doesn't clash with a running copy of the app.
        var shortcut = GlobalShortcut(keyCode: kVK_F19, modifiers: controlKey | optionKey | shiftKey) { presses += 1 }
        XCTAssertNotNil(shortcut)

        // What macOS sends the app when the keys are pressed.
        func press() {
            var event: EventRef?
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
            SendEventToEventTarget(event, GetEventDispatcherTarget())
            ReleaseEvent(event)
        }
        press()
        XCTAssertEqual(presses, 1)
        shortcut = nil
        press()
        XCTAssertEqual(presses, 1)
    }

    func testRightClickMenu() {
        let delegate = AppDelegate()
        let items = delegate.makeMenu().items
        XCTAssertEqual(items.filter { !$0.isSeparatorItem }.map(\.title).first, "Open Flick")
        XCTAssertEqual(items.last?.title, "Quit Flick")
        XCTAssertTrue(items.contains { $0.title == "Open at Login" })
        // Everything clickable leads somewhere.
        for item in items where item.action != nil && item.target != nil {
            XCTAssertTrue(item.target!.responds(to: item.action!), item.title)
        }
    }
}
