import Testing
@testable import PanelerCore

/// The window's Back and Forward (⌘[ / ⌘], mouse side buttons, swipes).
struct NavHistoryTests {
    @Test func backAndForwardRetraceThePlacesVisited() {
        var h = NavHistory("positions")
        #expect(!h.canGoBack && !h.canGoForward)
        h.go(to: "zones")
        h.go(to: "layouts")
        let moved1 = h.goBack()
        #expect(moved1 && h.current == "zones")
        let moved2 = h.goBack()
        #expect(moved2 && h.current == "positions")
        let moved3 = h.goBack()
        #expect(!moved3 && h.current == "positions")
        let moved4 = h.goForward()
        #expect(moved4 && h.current == "zones")
        let moved5 = h.goForward()
        #expect(moved5 && h.current == "layouts")
        let moved6 = h.goForward()
        #expect(!moved6)
    }

    @Test func goingSomewhereNewClearsForward() {
        var h = NavHistory("positions")
        h.go(to: "displays")
        h.goBack()
        h.go(to: "general")
        #expect(!h.canGoForward)
        #expect(h.backList == ["positions"])
    }

    @Test func goingWhereTheWindowIsRecordsNothing() {
        var h = NavHistory("positions")
        h.go(to: "positions")
        #expect(!h.canGoBack)
    }

    /// A page's own way back is Back when it leads where Back would.
    @Test func pageBackButtonIsBackWhenItLeadsWhereBackWould() {
        var h = NavHistory("positions")
        h.go(to: "zones")
        h.goUp(to: "positions")
        #expect(h.current == "positions" && h.forwardList == ["zones"])
        // Anywhere else it is a new place.
        var opened = NavHistory("layouts")
        opened.go(to: "zones")
        opened.goUp(to: "positions")
        #expect(opened.backList == ["layouts", "zones"] && !opened.canGoForward)
    }

    @Test func backKeepsTheLimit() {
        var h = NavHistory(0)
        for i in 1...(NavHistory<Int>.limit + 10) { h.go(to: i) }
        #expect(h.backList.count == NavHistory<Int>.limit)
        #expect(h.backList.first == 10)
    }

    /// Places that stop existing drop out, and the window on one moves to the fallback.
    @Test func placesThatAreGoneAreDropped() {
        var h = NavHistory("positions")
        h.go(to: "zones")
        h.go(to: "positions")
        h.go(to: "hints")
        h.goBack()
        h.removeAll(where: { $0 == "zones" || $0 == "hints" }, fallback: "positions")
        #expect(h.current == "positions")
        #expect(h.backList.isEmpty && h.forwardList.isEmpty)

        var g = NavHistory("general")
        g.go(to: "zones")
        g.go(to: "agents")
        g.removeAll(where: { $0 == "zones" }, fallback: "positions")
        #expect(g.current == "agents" && g.backList == ["general"])
    }

    @Test func inputDirections() {
        #expect(NavDirection.mouseButton(3) == .back)
        #expect(NavDirection.mouseButton(4) == .forward)
        #expect(NavDirection.mouseButton(2) == nil)
        #expect(NavDirection.swipe(deltaX: 1) == .back)
        #expect(NavDirection.swipe(deltaX: -1) == .forward)
        #expect(NavDirection.swipe(deltaX: 0) == nil)
        #expect(NavDirection.scrollSwipe(deltaX: 6, deltaY: 1) == .back)
        #expect(NavDirection.scrollSwipe(deltaX: -6, deltaY: 2) == .forward)
        // Mostly up or down is scrolling the page.
        #expect(NavDirection.scrollSwipe(deltaX: 2, deltaY: 6) == nil)
    }
}
