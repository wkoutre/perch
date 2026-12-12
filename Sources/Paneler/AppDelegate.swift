import AppKit
import Combine
import PanelerCore
import PanelerSystem
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var model: Model!
    private var server: AgentServer?
    private var watcher: ConfigWatcher?
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var tourWindow: NSWindow?
    private var tour: TourModel!
    /// The dot on the menu bar icon while something is new. It goes once the
    /// menu has been opened this run; the menu keeps offering What's New.
    private let newsDot = NSView()
    private var newsNoticed = false
    private var tourWatch: AnyCancellable?
    private var replacingTour = false
    private let capturePanel = CapturePanel()
    private let saveLayoutPanel = SaveLayoutPanel()
    private var dragSnap: DragSnap?

    private var actions: AppActions {
        AppActions(
            newPosition: { [weak self] in self?.newPosition() },
            addPlace: { [weak self] id, append in self?.addPlace(id, append: append) },
            showTour: { [weak self] mode, topic in self?.showTour(mode, topic: topic) },
            showSettings: { [weak self] page in
                if let page { self?.model.page = page }
                self?.showSettings(offerTour: false)
            },
            tour: tour
        )
    }

    /// An accessory app gets no menus of its own, but macOS still routes ⌘W,
    /// ⌘C, ⌘V and the rest through the main menu while one of its windows is
    /// in front. Without it those keys do nothing in Settings.
    private func setUpMainMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        func item(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
            mi.keyEquivalentModifierMask = mods
            return mi
        }
        _ = submenu("Paneler", [
            item("Hide Paneler", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Paneler", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        // Back and Forward through the Settings pages, as in Finder and
        // browsers. The mouse's side buttons and trackpad swipes do the same (NavInput).
        let back = item("Back", #selector(goBack(_:)), "["), forward = item("Forward", #selector(goForward(_:)), "]")
        back.target = self
        forward.target = self
        _ = submenu("Go", [back, forward])
        let window = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            // Same as the red button: the window closes and Paneler keeps running.
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Perch is now Paneler. Sparkle keeps an updated app's file name, so a
        // Mac that ran Perch has the new app at .../Perch.app: rename it and
        // start again from there, so Finder, Spotlight and Launchpad say Paneler.
        if FormerAppName.renameAndRelaunch() { return }
        if (ProcessInfo.processInfo.environment["PANELER_HOME"] ?? "").isEmpty {
            for line in FormerName.migrate(applicationSupport: Locations.applicationSupport) { NSLog("Paneler: %@", line) }
            if FileManager.default.fileExists(atPath: CommandPaths.helper.path) {
                FormerName.migrateCommand(bin: CommandPaths.bin, helper: CommandPaths.helper)
            }
        }
        let locations = Locations.resolve()

        // One Paneler at a time: a second copy hands over to the first and quits.
        if AgentServer.isServed(at: locations.socket.path) {
            NSApp.terminate(nil)
            return
        }

        let host = AppHost()
        let agent = Agent(system: MacWindowSystem(), locations: locations, host: host)
        model = Model(agent: agent)
        host.model = model
        host.app = self
        tour = TourModel(model: model, welcomedBeforeTour: host.welcomedBeforeTour)
        tour.onEnd = { [weak self] mode in self?.tourEnded(mode) }
        model.onSettingsFolderChange = { [weak self] folder in self?.watch(folder) }
        model.onSaveLayout = { [weak self] id in
            guard let self else { return }
            self.saveLayoutPanel.show(model: self.model, updating: id)
        }

        // CLI requests run on the same serial agent queue as the menu, Settings
        // and shortcuts, so commands never run at the same time. The socket
        // threads are never the main thread, so waiting on the queue is safe.
        let queue = model.queue
        let server = AgentServer(path: locations.socket.path) { command, input in queue.sync { agent.handle(command, input) } }
        do { try server.start() } catch { model.lastError = "\(error)" }
        self.server = server

        watch(locations.settings)
        dragSnap = DragSnap(model: model)
        _ = Updater.shared
        setUpMainMenu()
        NavInput.install(model: model) { [weak self] in self?.settingsWindow }
        setUpStatusItem()
        model.reload()
        tourWatch = tour.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.updateNewsDot() }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.model.lastApp = app }
        }
        model.lastApp = NSWorkspace.shared.frontmostApplication.flatMap {
            $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0
        }

        // macOS posts this whenever any app's Accessibility permission changes.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            // The new value is readable a moment after the notification.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.model.reload() }
        }
        model.noteDisplays()
        // Displays came or went, or changed resolution: refresh what the window
        // shows, and put back a layout saved for these displays.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.reload()
                self?.model.applyAutoLayout()
            }
        }

        // PANELER_APPEARANCE, PANELER_OPEN_SETTINGS=<page>, PANELER_SHOW=capture,
        // PANELER_TOUR=off|welcome|new: for screenshots and tests, without
        // touching the Mac's own settings.
        let env = ProcessInfo.processInfo.environment
        if let a = env["PANELER_APPEARANCE"] { NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua) }
        if let dir = env["PANELER_SNAPSHOT_DIR"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [self] in
                Snapshots.run(into: URL(fileURLWithPath: dir, isDirectory: true), model: model, actions: actions)
            }
        } else if let page = env["PANELER_OPEN_SETTINGS"] {
            model.page = Page(rawValue: page) ?? .positions
            showSettings(offerTour: false)
        } else if offerTourAtLaunch(env) {
            // The first run, once (docs/tour.md). What's New never opens by itself.
        } else if !model.accessibility {
            model.promptForAccessibility()
            showSettings(offerTour: false)
        }
        if env["PANELER_SHOW"] == "capture" { newPosition() }
    }

    /// Opening Paneler again (Finder, Spotlight, `open -a Paneler`) shows Settings,
    /// so it's reachable with the menu bar icon hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.stop()
        watcher?.stop()
    }

    private func watch(_ folder: URL) {
        watcher?.stop()
        watcher = ConfigWatcher(folder: folder) { [weak self] in self?.model.reload() }
        watcher?.start()
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "macwindow.badge.plus", accessibilityDescription: "Paneler")
        if let button = item.button {
            newsDot.wantsLayer = true
            newsDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            newsDot.layer?.cornerRadius = 3
            newsDot.translatesAutoresizingMaskIntoConstraints = false
            newsDot.isHidden = true
            newsDot.setAccessibilityElement(false)
            button.addSubview(newsDot)
            NSLayoutConstraint.activate([
                newsDot.widthAnchor.constraint(equalToConstant: 6), newsDot.heightAnchor.constraint(equalToConstant: 6),
                newsDot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
                newsDot.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
            ])
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        newsNoticed = true
        updateNewsDot()
        if !model.accessibility {
            menu.addItem(item("Allow Paneler to Move Windows…", #selector(openAccessibility), symbol: "lock.open"))
            menu.addItem(.separator())
        }
        if let error = model.configError {
            let bad = NSMenuItem(title: "paneler.json has a problem", action: #selector(showSettingsAction), keyEquivalent: "")
            bad.target = self
            bad.toolTip = error
            bad.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            menu.addItem(bad)
            menu.addItem(.separator())
        }
        menu.addItem(.sectionHeader(title: "Positions"))
        if model.config.positions.isEmpty {
            let none = NSMenuItem(title: "No positions yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        let main = model.screens.first { $0.main } ?? model.screens.first
        for position in model.config.positions {
            let i = item(position.name, #selector(snapPosition(_:)))
            i.representedObject = position.id
            if let main {
                let place = PositionResolver.places(of: position, config: model.config, on: main, displays: model.screens).places.first
                i.image = AppDelegate.placeGlyph(display: main.frame, place: place)
            }
            if let text = position.shortcut, let s = try? Shortcut(text) { i.setShortcut(s) }
            if let problem = model.shortcutProblems[position.id] { i.toolTip = problem }
            menu.addItem(i)
        }
        if model.screens.count > 1 {
            menu.addItem(.separator())
            for action in Action.displayMoves {
                let i = item(action.name, #selector(moveToDisplayAction(_:)))
                i.representedObject = action.rawValue
                if let text = model.config.shortcuts[action.rawValue], let s = try? Shortcut(text) { i.setShortcut(s) }
                if let problem = model.shortcutProblems[action.hotKeyID] { i.toolTip = problem }
                menu.addItem(i)
            }
        }
        if !model.config.layouts.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Layouts"))
            for layout in model.config.layouts {
                let i = item("Put Back \(layout.name)", #selector(applyLayoutAction(_:)), symbol: "rectangle.3.group")
                i.representedObject = layout.id
                if let text = layout.shortcut, let s = try? Shortcut(text) { i.setShortcut(s) }
                if let problem = model.shortcutProblems[Model.layoutPrefix + layout.id] { i.toolTip = problem }
                menu.addItem(i)
            }
        }
        menu.addItem(.separator())
        menu.addItem(item("New Position From a Window…", #selector(newPositionAction), symbol: "macwindow.badge.plus"))
        menu.addItem(item("Ready-Made Positions…", #selector(showPositions), symbol: "rectangle.split.2x1"))
        let save = item("Save Windows as a Layout…", #selector(saveLayoutAction), symbol: "square.and.arrow.down")
        if let text = model.config.shortcuts[Action.saveLayout.rawValue], let s = try? Shortcut(text) { save.setShortcut(s) }
        if let problem = model.shortcutProblems[Action.saveLayout.hotKeyID] { save.toolTip = problem }
        menu.addItem(save)
        let hints = item("Show Keyboard Hints", #selector(showHintsAction), symbol: "keyboard")
        if let text = model.config.shortcuts[Action.showHints.rawValue], let s = try? Shortcut(text) { hints.setShortcut(s) }
        if let problem = model.shortcutProblems[Action.showHints.hotKeyID] { hints.toolTip = problem }
        menu.addItem(hints)
        menu.addItem(.separator())
        let updater = Updater.shared
        if let version = updater.readyVersion {
            menu.addItem(item("Restart to Update to Paneler \(version)", #selector(restartToUpdate), symbol: "arrow.clockwise.circle"))
        } else if let version = updater.foundVersion {
            menu.addItem(item("Update to Paneler \(version)…", #selector(checkForUpdates), symbol: "arrow.down.circle"))
        } else if updater.isAvailable {
            menu.addItem(item("Check for Updates…", #selector(checkForUpdates), symbol: "arrow.triangle.2.circlepath"))
        }
        let news = tour.news
        if news.isEmpty {
            menu.addItem(item("Show the Tour…", #selector(showTourAction), symbol: "sparkles"))
        } else {
            let whatsNew = item("What's New in Paneler…", #selector(showTourAction), symbol: "sparkles")
            whatsNew.toolTip = news.map(\.step.title).joined(separator: "\n")
            menu.addItem(whatsNew)
        }
        menu.addItem(item("Settings…", #selector(showSettingsAction), key: ",", symbol: "gearshape"))
        menu.addItem(item("Quit Paneler", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", symbol: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        if let symbol { i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return i
    }

    /// A position's place on the main display as a 16 pt template glyph: the
    /// display's outline with the place filled in, FrameMap at menu size. The
    /// menu tints it, so it reads in light and dark.
    static func placeGlyph(display: Rect, place: Rect?) -> NSImage {
        let size = NSSize(width: 18, height: 14)
        let image = NSImage(size: size, flipped: true) { bounds in
            let screen = bounds.insetBy(dx: 1, dy: 1.5)
            let outline = NSBezierPath(roundedRect: screen, xRadius: 2, yRadius: 2)
            outline.lineWidth = 1.2
            NSColor.black.setStroke()
            outline.stroke()
            guard let place else { return true }
            let sx = screen.width / max(display.w, 1), sy = screen.height / max(display.h, 1)
            let r = NSRect(x: screen.minX + (place.x - display.x) * sx, y: screen.minY + (place.y - display.y) * sy,
                           width: place.w * sx, height: place.h * sy)
                .intersection(screen).insetBy(dx: 1.6, dy: 1.6)
            guard r.width > 0, r.height > 0 else { return true }
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: 1, yRadius: 1).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    // The same `updates.check` and `updates.install` commands the CLI runs.
    @objc private func checkForUpdates() { model.run("updates.check", reload: false) }
    @objc private func restartToUpdate() { model.run("updates.install", reload: false) }

    @objc private func snapPosition(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model.snap(id)
    }

    @objc private func moveToDisplayAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = Action(rawValue: raw) else { return }
        model.moveToDisplay(action)
    }

    @objc private func applyLayoutAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model.applyLayout(id)
    }

    @objc private func saveLayoutAction() { model.beginSavingLayout() }

    /// Hints for the app in front: opening the menu bar menu leaves it in front.
    @objc private func showHintsAction() { model.showHints() }

    @objc private func openAccessibility() {
        model.promptForAccessibility()
        model.openAccessibilitySettings()
    }

    @objc private func showSettingsAction() { showSettings() }

    @objc private func showTourAction() { showTour(tour.news.isEmpty ? .replay : .whatsNew) }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc func goBack(_ sender: Any?) { model.goBack() }
    @objc func goForward(_ sender: Any?) { model.goForward() }

    @objc private func newPositionAction() { newPosition() }

    @objc private func showPositions() {
        model.page = .positions
        showSettings()
    }

    /// The live capture panel: shows which window it will save, then saves it.
    func newPosition() {
        capturePanel.show(model: model, mode: .new)
    }

    func addPlace(_ position: String, append: Bool) {
        capturePanel.show(model: model, mode: .place(position: position, append: append))
    }

    // MARK: - Settings

    /// Settings, opened by the person: the moment for the first run if it
    /// hasn't happened yet (Paneler was started by the paneler command, say).
    func showSettings(offerTour: Bool = true) {
        if offerTour, !tour.seen.welcomed, tourOverride != "off", showTour(.welcome) { return }
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "Paneler"
            // The navigation column and the page run up under the traffic
            // lights, like System Settings and betterlink.
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(model: model, actions: actions))
            window.center()
            window.setFrameAutosaveName("PerchSettings")  // stored before the rename
            settingsWindow = window
        }
        model.reload()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Tour

    /// Where the welcome Paneler had before the tour (0.1.16 and older) noted
    /// it was seen. Read once, so a Mac that saw it starts the tour from there.
    nonisolated static let welcomedKey = "PerchWelcomed"  // stored before the rename; kept so nobody is welcomed twice

    /// PANELER_TOUR (off, welcome, new); the older PANELER_NO_WELCOME=1 and
    /// PANELER_SHOW=welcome still work.
    private var tourOverride: String? {
        let env = ProcessInfo.processInfo.environment
        if let o = env["PANELER_TOUR"] { return o }
        if env["PANELER_NO_WELCOME"] == "1" { return "off" }
        if env["PANELER_SHOW"] == "welcome" { return "welcome" }
        return nil
    }

    /// The first run, once, when the person started Paneler. Started by the
    /// paneler command (an agent setting Paneler up), it waits for the person to
    /// open Settings instead of covering their screen.
    private func offerTourAtLaunch(_ env: [String: String]) -> Bool {
        let override = tourOverride
        if env["PANELER_LAUNCHED_BY"] == "cli", override == nil { return false }
        guard let mode = Tour.modeAtLaunch(seen: tour.seen, override: override) else { return false }
        return showTour(mode)
    }

    /// Opens the tour window on a plan. False when there is nothing to show.
    @discardableResult
    func showTour(_ mode: TourPlan.Mode, topic: String? = nil) -> Bool {
        // Another showing asked for while one is open replaces it: the old one
        // ends (caught up), without closing the window or opening Settings.
        if tour.session != nil {
            replacingTour = true
            tour.finish()
            replacingTour = false
        }
        guard tour.start(mode, topic: topic) else { return false }
        if tourWindow == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: TourLayout.window),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Paneler Tour"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: TourView(tour: tour, model: model, actions: actions))
            window.center()
            // Closing the window is Skip: the tour is over and doesn't come back by itself.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.tour.finish() }
            }
            tourWindow = window
        }
        model.reload()
        NSApp.activate()
        tourWindow?.makeKeyAndOrderFront(nil)
        return true
    }

    /// The tour finished, was skipped or closed. After the first run, Settings
    /// opens on Positions, where the shortcuts are.
    private func tourEnded(_ mode: TourPlan.Mode) {
        if replacingTour { return }
        if tourWindow?.isVisible == true { tourWindow?.close() }
        if mode == .welcome { showSettings(offerTour: false) }
    }

    private func updateNewsDot() {
        newsDot.isHidden = newsNoticed || tour.news.isEmpty
        statusItem?.button?.setAccessibilityLabel(newsDot.isHidden ? "Paneler" : "Paneler, something new")
    }

    /// A `paneler tour` command changed what was seen.
    func tourReloaded() { tour.reload() }

    /// `paneler tour show` or `paneler tour new`, from the agent queue.
    func showTour(_ request: TourRequest) {
        showTour(request.mode, topic: request.topic)
    }
}

/// The paneler command inside this app, and where `paneler command install` links it.
enum CommandPaths {
    static var helper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/paneler") }
    static var bin: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin") }
}

extension NSMenuItem {
    /// Shows a position's shortcut beside it, as menus show their own.
    func setShortcut(_ s: Shortcut) {
        let special: [String: Int] = ["left": NSLeftArrowFunctionKey, "right": NSRightArrowFunctionKey, "up": NSUpArrowFunctionKey,
                                      "down": NSDownArrowFunctionKey, "return": 0x0D, "tab": 0x09, "space": 0x20, "escape": 0x1B,
                                      "delete": 0x08, "home": NSHomeFunctionKey, "end": NSEndFunctionKey,
                                      "pageup": NSPageUpFunctionKey, "pagedown": NSPageDownFunctionKey]
        let symbols: [String: String] = ["minus": "-", "equal": "=", "leftbracket": "[", "rightbracket": "]", "semicolon": ";",
                                         "quote": "'", "comma": ",", "period": ".", "slash": "/", "backslash": "\\", "grave": "`"]
        if let code = special[s.key], let scalar = UnicodeScalar(code) {
            keyEquivalent = String(Character(scalar))
        } else if s.key.hasPrefix("f"), let n = Int(s.key.dropFirst()), let scalar = UnicodeScalar(NSF1FunctionKey + n - 1) {
            keyEquivalent = String(Character(scalar))
        } else {
            keyEquivalent = symbols[s.key] ?? s.key
        }
        var mask: NSEvent.ModifierFlags = []
        if s.modifiers.contains(.control) { mask.insert(.control) }
        if s.modifiers.contains(.option) { mask.insert(.option) }
        if s.modifiers.contains(.shift) { mask.insert(.shift) }
        if s.modifiers.contains(.command) { mask.insert(.command) }
        keyEquivalentModifierMask = mask
    }
}

/// The app's side of the agent commands that need the running app.
final class AppHost: AgentHost, @unchecked Sendable {
    weak var model: Model?
    weak var app: AppDelegate?

    func showTour(_ request: TourRequest) throws {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.app?.showTour(request) } }
    }

    func showHints(_ request: HintsRequest) throws {
        let scope = request.scope
        DispatchQueue.main.async { MainActor.assumeIsolated { self.model?.showHints(scope) } }
    }

    func tourChanged() {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.app?.tourReloaded() } }
    }

    /// Only for the Mac's own Paneler: a PANELER_HOME starts as a new Mac.
    var welcomedBeforeTour: Bool {
        if let home = ProcessInfo.processInfo.environment["PANELER_HOME"], !home.isEmpty { return false }
        return UserDefaults.standard.bool(forKey: AppDelegate.welcomedKey)
    }

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Built into the app, so read once.
    static let changelog = Changelog.bundled()
    var changelog: Changelog? { Self.changelog }

    func shortcutProblems() -> [String: String] {
        if Thread.isMainThread { return MainActor.assumeIsolated { model?.hotKeys.problems ?? [:] } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { model?.hotKeys.problems ?? [:] } }
    }

    func systemTiling() -> SystemTiling? { MacTiling.read() }
    func reduceMotion() -> Bool? { MacWindowSystem.reduceMotion() }

    func preview(_ placement: Placement) throws {
        let target = placement.target
        DispatchQueue.main.async { MainActor.assumeIsolated { Overlays.preview(target) } }
    }

    func configChanged() {
        // The file watcher sees the write too; this makes a CLI change take
        // effect before the command returns to the agent.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.model?.reload() } }
    }

    func openAtLogin(_ set: Bool?) throws -> Bool {
        let service = SMAppService.mainApp
        if let set {
            do {
                if set { try service.register() } else { try service.unregister() }
            } catch {
                throw PanelerError(.ioFailed, "macOS refused to change Open at Login: \(error.localizedDescription)",
                                 hint: "Check System Settings › General › Login Items, then run `paneler login set \(set ? "on" : "off")`.")
            }
            let now = service.status
            DispatchQueue.main.async { MainActor.assumeIsolated { self.model?.openAtLogin = now == .enabled } }
            if set, now == .requiresApproval {
                throw PanelerError(.notAvailable, "macOS wants you to allow Paneler under Login Items first.",
                                 hint: "Turn Paneler on in System Settings › General › Login Items, then run `paneler login status`.")
            }
        }
        return service.status == .enabled
    }

    /// The updater lives on the main thread; agent commands run on the agent
    /// queue, which may wait for the main thread (never the other way round).
    private func onMain<T>(_ body: @MainActor () throws -> T) throws -> T {
        if Thread.isMainThread { return try MainActor.assumeIsolated(body) }
        return try DispatchQueue.main.sync { try MainActor.assumeIsolated(body) }
    }

    func updateSettings(_ change: UpdateChange?) throws -> UpdateState {
        try onMain {
            if let change { try Updater.shared.apply(change) }
            return Updater.shared.state
        }
    }

    func updateNow(_ action: UpdateAction) throws -> UpdateState {
        try onMain {
            switch action {
            case .check: try Updater.shared.checkNow()
            case .install: try Updater.shared.restartToUpdate()
            }
            return Updater.shared.state
        }
    }

    /// Links Contents/Helpers/paneler into ~/.local/bin. Anything already there
    /// that isn't a link to a Paneler.app's command (another program called
    /// paneler) is left alone.
    private var helper: URL { CommandPaths.helper }
    private var bin: URL { CommandPaths.bin }

    func commandLink(shellPath: String?) -> CommandLink? {
        guard FileManager.default.fileExists(atPath: helper.path) else { return nil }
        let link = bin.appendingPathComponent("paneler")
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        let exists = target != nil || FileManager.default.fileExists(atPath: link.path)
        let current = target.map { URL(fileURLWithPath: $0).standardizedFileURL.path == helper.standardizedFileURL.path } ?? false
        return CommandLink(path: link.path, target: exists ? (target ?? link.path) : nil, current: current,
                           onPath: shellPath.map { $0.split(separator: ":").contains(Substring(bin.path)) })
    }

    func installCommand(shellPath: String?) throws -> InstalledCommand {
        let helper = self.helper
        let fm = FileManager.default
        guard fm.fileExists(atPath: helper.path) else {
            throw PanelerError(.notAvailable, "This copy of Paneler has no paneler command inside (a development build).",
                             hint: "Run `make build`, open dist/Paneler.app, then run `paneler command install`.")
        }
        let link = bin.appendingPathComponent("paneler")
        let other = PanelerError(.ioFailed, "\(link.path) belongs to another program, so Paneler left it alone.",
                               hint: "Move it away, then run `paneler command install` again.")
        do {
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            if (try? fm.attributesOfItem(atPath: link.path)) != nil {
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: link.path),
                      dest.hasSuffix(".app/Contents/Helpers/paneler") else { throw other }
                try fm.removeItem(at: link)
            }
            try fm.createSymbolicLink(at: link, withDestinationURL: helper)
        } catch let e as PanelerError {
            throw e
        } catch {
            throw PanelerError(.ioFailed, "Couldn't link \(link.path): \(error.localizedDescription)",
                             hint: "Check that ~/.local/bin is yours and writable, then run `paneler command install`.")
        }
        let onPath = shellPath.map { $0.split(separator: ":").contains(Substring(bin.path)) }
        return InstalledCommand(path: link.path, target: helper.path, onPath: onPath)
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Back and Forward only while Settings is in front with somewhere to go
    /// and no sheet over it; every other item stays as it was.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(goBack(_:)): NavInput.available(in: settingsWindow) && model.can(.back)
        case #selector(goForward(_:)): NavInput.available(in: settingsWindow) && model.can(.forward)
        default: true
        }
    }
}
