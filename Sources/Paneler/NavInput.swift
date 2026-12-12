import AppKit
import PanelerCore

/// Back and Forward through the Settings pages from the keyboard, the mouse
/// and the trackpad, for the Settings window only and never under a sheet:
/// - ⌘[ and ⌘] (the Go menu, which macOS reads key equivalents from)
/// - a mouse's side buttons (buttons 3 and 4)
/// - a three-finger swipe, when Trackpad settings swipe between pages with three fingers
/// - a two-finger sideways swipe, when they swipe with two (the default), tracked like Safari's
@MainActor
enum NavInput {
    private static var monitor: Any?

    /// Whether Settings may go Back or Forward now: it is in front with
    /// nothing over its pages.
    static func available(in window: NSWindow?) -> Bool {
        guard let window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        return true
    }

    static func install(model: Model, window: @escaping () -> NSWindow?) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp, .swipe, .scrollWheel]) { event in
            MainActor.assumeIsolated { handle(event, model: model, window: window()) }
        }
    }

    /// Returns nil for an event it used, so nothing else acts on it.
    private static func handle(_ event: NSEvent, model: Model, window: NSWindow?) -> NSEvent? {
        guard let window, event.window === window, available(in: window) else { return event }
        switch event.type {
        case .otherMouseDown, .otherMouseUp:
            guard let dir = NavDirection.mouseButton(event.buttonNumber) else { return event }
            // Act once, on the press, as browsers do; the release goes nowhere.
            if event.type == .otherMouseDown { model.go(dir) }
            return nil
        case .swipe:
            guard let dir = NavDirection.swipe(deltaX: Double(event.deltaX)) else { return event }
            model.go(dir)
            return nil
        case .scrollWheel:
            return trackScrollSwipe(event, model: model) ? nil : event
        default:
            return event
        }
    }

    /// Starts a two-finger swipe between pages on the first scroll of a
    /// sideways gesture with somewhere to go, and goes there when the fingers
    /// lift past the halfway mark; AppKit draws nothing, so the page simply
    /// changes, like System Settings.
    private static func trackScrollSwipe(_ event: NSEvent, model: Model) -> Bool {
        guard event.phase == .began, event.hasPreciseScrollingDeltas, NSEvent.isSwipeTrackingFromScrollEventsEnabled,
              let dir = NavDirection.scrollSwipe(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY)),
              model.can(dir) else { return false }
        var done = false
        event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount],
                              dampenAmountThresholdMin: dir == .back ? 0 : -1,
                              max: dir == .back ? 1 : 0) { _, phase, _, _ in
            guard phase == .ended, !done else { return }
            done = true
            MainActor.assumeIsolated { model.go(dir) }
        }
        return true
    }
}
