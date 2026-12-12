import Foundation

/// Back and Forward through the places a window has shown, as in a browser:
/// going somewhere new puts the place you left on the Back list and clears
/// Forward; Back and Forward move one place along. Only the window's own
/// navigation is recorded (a page), never a sheet or a panel.
public struct NavHistory<Place: Equatable>: Equatable {
    /// Where the window is.
    public private(set) var current: Place
    /// Places Back returns to, oldest first; the last is the next one.
    public private(set) var backList: [Place] = []
    /// Places Forward returns to, oldest first; the last is the next one.
    public private(set) var forwardList: [Place] = []

    /// How many places Back keeps.
    public static var limit: Int { 50 }

    public init(_ start: Place) { current = start }

    public var canGoBack: Bool { !backList.isEmpty }
    public var canGoForward: Bool { !forwardList.isEmpty }

    /// Goes to `place`. Going where the window already is records nothing.
    public mutating func go(to place: Place) {
        guard place != current else { return }
        backList.append(current)
        if backList.count > Self.limit { backList.removeFirst(backList.count - Self.limit) }
        forwardList.removeAll()
        current = place
    }

    /// Goes to `place` the way a page's own back button would: when `place`
    /// is the place Back returns to, that is Back (so Forward comes here
    /// again); anywhere else it is a new place.
    public mutating func goUp(to place: Place) {
        if backList.last == place { goBack() } else { go(to: place) }
    }

    @discardableResult public mutating func goBack() -> Bool {
        guard let place = backList.popLast() else { return false }
        forwardList.append(current)
        current = place
        return true
    }

    @discardableResult public mutating func goForward() -> Bool {
        guard let place = forwardList.popLast() else { return false }
        backList.append(current)
        current = place
        return true
    }

    /// Drops the places that no longer exist, so Back and Forward never land
    /// on one. When the window is on
    /// one, it moves to `fallback` without recording the place it left.
    public mutating func removeAll(where gone: (Place) -> Bool, fallback: Place) {
        backList.removeAll(where: gone)
        forwardList.removeAll(where: gone)
        if gone(current) { current = fallback }
        // Dropping places can leave the same place twice in a row.
        backList = Self.collapsed(backList + [current]).dropLast()
        forwardList = Array(Self.collapsed([current] + forwardList.reversed()).dropFirst().reversed())
    }

    private static func collapsed(_ places: [Place]) -> [Place] {
        places.reduce(into: []) { out, p in if out.last != p { out.append(p) } }
    }
}

/// Which way a mouse button, a swipe or a key goes in a window's history.
public enum NavDirection: Equatable, Sendable {
    case back, forward

    /// The side buttons of a mouse: macOS numbers them 3 (back) and 4
    /// (forward), as browsers and Finder read them.
    public static func mouseButton(_ number: Int) -> NavDirection? {
        switch number {
        case 3: .back
        case 4: .forward
        default: nil
        }
    }

    /// A three-finger swipe (Trackpad's "Swipe between pages" set to three
    /// fingers): AppKit gives deltaX 1 for a swipe left, which browsers take
    /// as Back, and -1 for Forward.
    public static func swipe(deltaX: Double) -> NavDirection? {
        deltaX > 0 ? .back : deltaX < 0 ? .forward : nil
    }

    /// Whether the first scroll of a two-finger gesture can start a swipe
    /// between pages, and which way: mostly sideways, as WebKit reads it
    /// (`scrollingDeltaX` above 0 is Back). Up and down stay scrolling.
    public static func scrollSwipe(deltaX: Double, deltaY: Double) -> NavDirection? {
        guard abs(deltaX) > abs(deltaY) else { return nil }
        return swipe(deltaX: deltaX)
    }
}
