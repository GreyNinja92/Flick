import AppKit
import RemoteCore
import SwiftUI

/// The clickpad: drag or two-finger scroll to swipe, click the middle to select, click an edge to step that way.
struct TouchPad: NSViewRepresentable {
    let model: RemoteModel
    @Binding var isPressed: Bool

    func makeNSView(context: Context) -> TouchPadView { TouchPadView(model: model) }

    func updateNSView(_ view: TouchPadView, context: Context) {
        view.onPressChange = { isPressed = $0 }
    }
}

final class TouchPadView: NSView {
    private let model: RemoteModel
    var onPressChange: ((Bool) -> Void)?

    private enum Gesture {
        case none
        case undecided(start: NSPoint, button: RemoteButton, hold: Timer)
        case holding(RemoteButton)
        case swiping
    }
    private var gesture = Gesture.none
    private var scrollPosition: CGPoint?
    private var lastWheelStep = Date.distantPast

    init(model: RemoteModel) {
        self.model = model
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Select")
        setAccessibilityHelp("Drag to swipe, click to select")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        model.tap(.select)
        return true
    }

    // MARK: Clicking and dragging

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        let button = button(at: start)
        let hold = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.gesture = .holding(button)
                self?.model.press(button)
            }
        }
        RunLoop.main.add(hold, forMode: .common)
        gesture = .undecided(start: start, button: button, hold: hold)
        onPressChange?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch gesture {
        case .undecided(let start, _, let hold) where hypot(point.x - start.x, point.y - start.y) > 4:
            hold.invalidate()
            gesture = .swiping
            onPressChange?(false)
            model.touch(.began, scaled(start))
            model.touch(.moved, scaled(point))
        case .swiping:
            model.touch(.moved, scaled(point))
        default: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch gesture {
        case .undecided(_, let button, let hold):
            hold.invalidate()
            model.tap(button)
        case .holding(let button): model.release(button)
        case .swiping: model.touch(.ended, scaled(convert(event.locationInWindow, from: nil)))
        case .none: break
        }
        gesture = .none
        onPressChange?(false)
    }

    private func button(at point: NSPoint) -> RemoteButton {
        let x = point.x / bounds.width - 0.5, y = point.y / bounds.height - 0.5
        guard max(abs(x), abs(y)) > 0.3 else { return .select }
        return abs(x) > abs(y) ? (x < 0 ? .left : .right) : (y < 0 ? .up : .down)
    }

    private func scaled(_ point: NSPoint) -> CGPoint {
        CGPoint(x: point.x / bounds.width * 1000, y: point.y / bounds.height * 1000)
    }

    // MARK: Scrolling

    override func scrollWheel(with event: NSEvent) {
        // Follow the fingers, whichever way the user has scrolling set.
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        let dx = event.scrollingDeltaX * sign, dy = event.scrollingDeltaY * sign

        guard event.hasPreciseScrollingDeltas else { return step(dx, dy) }
        switch event.phase {
        case .began:
            scrollPosition = CGPoint(x: 500, y: 500)
            model.touch(.began, scrollPosition!)
        case .changed:
            guard var position = scrollPosition else { return }
            position.x = min(max(position.x + dx * 2.5, 0), 1000)
            position.y = min(max(position.y + dy * 2.5, 0), 1000)
            scrollPosition = position
            model.touch(.moved, position)
        case .ended, .cancelled:
            if let position = scrollPosition { model.touch(.ended, position) }
            scrollPosition = nil
        default: break // momentum: the Apple TV adds its own
        }
    }

    /// A notched mouse wheel moves the focus one step at a time.
    private func step(_ dx: CGFloat, _ dy: CGFloat) {
        guard max(abs(dx), abs(dy)) > 0, Date().timeIntervalSince(lastWheelStep) > 0.08 else { return }
        lastWheelStep = Date()
        // Wheels scroll content, so rolling towards you moves down regardless of finger direction.
        model.tap(abs(dx) > abs(dy) ? (dx < 0 ? .right : .left) : (dy < 0 ? .down : .up))
    }
}
