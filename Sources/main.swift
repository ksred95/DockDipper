import Cocoa
import ServiceManagement
import ApplicationServices

// MARK: - Private Dock API
// Toggles the Dock's auto-hide instantly, without `killall Dock`.
@_silgen_name("CoreDockSetAutoHideEnabled")
func CoreDockSetAutoHideEnabled(_ flag: Bool)
@_silgen_name("CoreDockGetAutoHideEnabled")
func CoreDockGetAutoHideEnabled() -> Bool

// MARK: - Types

enum DockEdge: String { case bottom, left, right }

struct DockGeometry {
    let rect: CGRect       // Dock footprint (CG coords: origin top-left of primary display)
    let visibleCG: CGRect  // usable screen area right now (excludes menu bar and visible Dock)
    let screenCG: CGRect   // full screen
    let edge: DockEdge
}

struct Win: Equatable {
    let id: Int
    let pid: pid_t
    let rect: CGRect
}

// MARK: - Monitor

final class DockMonitor {
    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "enabled")
            if enabled { wake() } else { timer?.invalidate(); timer = nil; restoreOriginal() }
        }
    }
    var margin: CGFloat {
        didSet { UserDefaults.standard.set(Double(margin), forKey: "margin"); wake() }
    }
    var maximiseHidesDock: Bool {
        didSet {
            UserDefaults.standard.set(maximiseHidesDock, forKey: "maximiseHidesDock")
            if !maximiseHidesDock { held.removeAll() }
            showStreak = 0; wake()
        }
    }
    var greenButtonMaximise: Bool {
        didSet {
            UserDefaults.standard.set(greenButtonMaximise, forKey: "greenButtonMaximise")
            updateHoverMenu()
        }
    }
    /// Shift-clicking the green button goes full screen. Only matters while `greenButtonMaximise` is on.
    var shiftFullScreen: Bool {
        didSet { UserDefaults.standard.set(shiftFullScreen, forKey: "shiftFullScreen") }
    }
    /// Hides the menu macOS shows when you hover over a green button. Only matters while `greenButtonMaximise` is on.
    var hideHoverMenu: Bool {
        didSet {
            UserDefaults.standard.set(hideHoverMenu, forKey: "hideHoverMenu")
            updateHoverMenu()
        }
    }

    /// Uses macOS's own hidden switch for that menu, which apps read when they open. `changedHoverMenu` records
    /// that the switch was set by us, so we never undo or replace a value you chose yourself.
    func updateHoverMenu(quitting: Bool = false) {
        let key = "NSZoomButtonShowMenu" as CFString, global = kCFPreferencesAnyApplication
        let hide = hideHoverMenu && greenButtonMaximise && !quitting
        let ours = UserDefaults.standard.bool(forKey: "changedHoverMenu")
        let current = CFPreferencesCopyValue(key, global, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard hide ? current == nil : ours else { return }
        CFPreferencesSetValue(key, hide ? kCFBooleanFalse : nil, global, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(global, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        if hide { UserDefaults.standard.set(true, forKey: "changedHoverMenu") }
        else { UserDefaults.standard.removeObject(forKey: "changedHoverMenu") }
    }
    /// Goes up whenever we resize a window or you press the mouse, which cancels any follow-ups still to come.
    private var releases = 0
    /// Frames of windows before we maximised them, so a second click can restore them.
    private var saved: [(AXUIElement, CGRect)] = []

    /// Your own Dock auto-hide setting, put back on quit. It is also saved to disk whenever we have changed
    /// the Dock away from it, so it survives a crash or force quit (see `setAutoHide`).
    private let originalAutoHide: Bool
    private static let savedOriginalKey = "originalAutoHide"
    private var lastApplied: Bool?
    private var showStreak = 0
    /// Leave the Dock and windows alone until this time (see `overviewIsOpen`).
    private var pausedUntil = Date.distantPast
    /// Keep the Dock hidden until this time, while a window we are maximising grows into its space.
    private var keepHiddenUntil = Date.distantPast
    private var timer: Timer?
    private let myPID = ProcessInfo.processInfo.processIdentifier
    /// Polling is quick while things are changing and slow once they have settled (see `tick`).
    private var busyUntil = Date.distantPast
    private var lastSnapshot: Snapshot?
    private var lastFullPass = Date.distantPast
    private struct Snapshot: Equatable { let wins: [Win]; let autoHide: Bool; let visible: [CGRect] }
    /// The last settled, un-maximised frame of each window (by window number), so it can be restored.
    private var normalFrames: [Int: CGRect] = [:]
    private var previousRects: [Int: CGRect] = [:]
    /// Maximised windows we've seen that we couldn't resize. Kept "overlapping" so the Dock doesn't flip-flop.
    private var held: [Int: CGRect] = [:]
    /// How many times we've retried stretching a held window once the Dock was actually hidden.
    private var heldTries: [Int: Int] = [:]

    /// Windows we saw maximised to the full screen. They are tracked through Accessibility (not window
    /// numbers), so we know when one is minimised/hidden and can put it back when it returns.
    private struct Tracked {
        let ax: AXUIElement
        let pid: pid_t
        var cgID: Int
        var lastFrame: CGRect
        var isFull = true     // still maximised at the last check
        var byMouse = false   // the mouse button was down while it stopped being maximised
        var away = false      // minimised or app hidden right now
        var tries = 0         // restore attempts since it came back
        var stable = 0        // ticks it has sat un-maximised without moving
        var fails = 0         // consecutive failed Accessibility reads
    }
    private var tracked: [Tracked] = []

    /// Optional diagnostics:  defaults write com.example.DockDipper debug -bool true
    /// then read ~/Library/Logs/DockDipper.log
    private lazy var debugOn = UserDefaults.standard.bool(forKey: "debug")
    private func log(_ msg: String) {
        guard debugOn else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DockDipper.log")
        let data = ("\(Date()) \(msg)\n").data(using: .utf8)!
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// Dock thickness, measured while it is visible. Written to disk only when it changes.
    private var cachedThickness: CGFloat? {
        didSet {
            if cachedThickness != oldValue { UserDefaults.standard.set(Double(cachedThickness ?? 0), forKey: "dockThickness") }
        }
    }
    /// The screen the Dock was on at the last look.
    private var dockScreenCG: CGRect?
    private let dockDefaults = UserDefaults(suiteName: "com.apple.dock")

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["enabled": true, "margin": 0.0, "maximiseHidesDock": true, "greenButtonMaximise": false,
                             "shiftFullScreen": true, "hideHoverMenu": true])
        enabled = d.bool(forKey: "enabled")
        margin = CGFloat(d.double(forKey: "margin"))
        maximiseHidesDock = d.bool(forKey: "maximiseHidesDock")
        greenButtonMaximise = d.bool(forKey: "greenButtonMaximise")
        shiftFullScreen = d.bool(forKey: "shiftFullScreen")
        hideHoverMenu = d.bool(forKey: "hideHoverMenu")
        let t = d.double(forKey: "dockThickness")
        cachedThickness = t > 0 ? CGFloat(t) : nil
        // A saved value means the last run ended without restoring the Dock, so trust it over the current state.
        originalAutoHide = d.object(forKey: Self.savedOriginalKey) as? Bool ?? CoreDockGetAutoHideEnabled()
    }

    func start() {
        // Never let an unresponsive app stall us for long (the default is several seconds).
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.showStreak = 0; self?.wake()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.wake() }
        // Listen only: this cannot delay or change clicks.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
            guard let self = self else { return }
            if e.type == .leftMouseDown { self.releases += 1 }   // you've taken over: stop adjusting any window
            guard self.enabled else { return }
            if e.type == .leftMouseDragged {
                if self.dragged != nil, let p = e.cgEvent?.location { self.mouseDragged(to: p) }
                return
            }
            self.stayBusy()
            if e.type == .leftMouseUp, let d = self.dragged, let p = e.cgEvent?.location {
                // After a quick flick, the window can still be catching up with the pointer.
                self.mouseDragged(to: p)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self = self, self.dragged?.from == d.from else { return }
                    self.mouseDragged(to: p)
                    self.dragged = nil
                }
                return
            }
            self.dragged = nil
            if e.type == .leftMouseDown, self.maximiseHidesDock, let p = e.cgEvent?.location,
               let t = self.tracked.first(where: { $0.isFull && !$0.away && $0.lastFrame.contains(p) && p.y - $0.lastFrame.minY <= 52 }) {
                self.dragged = (t, p)
            }
            if e.type == .leftMouseDown && e.clickCount == 2, let p = e.cgEvent?.location { self.sawDoubleClick(at: p) }
        }
        if enabled { wake() } else { restoreOriginal() }
    }

    /// Something happened: check now, and keep checking quickly for a few seconds.
    private func wake() {
        lastSnapshot = nil
        stayBusy()
        tick()
    }

    private func stayBusy() {
        guard enabled else { return }
        busyUntil = Date().addingTimeInterval(3)
        setInterval(0.1)
    }

    private func setInterval(_ interval: TimeInterval) {
        if let t = timer, t.isValid, t.timeInterval == interval { return }
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = interval * 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func restoreOriginal() {
        setAutoHide(originalAutoHide)
        lastApplied = nil
        showStreak = 0
        held.removeAll()
    }

    // MARK: Core logic

    func tick() {
        guard enabled else { return }
        let onScreen = onScreenWindows()
        // Mission Control reports windows at their shrunken thumbnail size, so nothing seems to touch the Dock.
        // Showing it then would squash maximised windows. Wait until the closing animation has finished too.
        if overviewIsOpen(onScreen) { pausedUntil = Date().addingTimeInterval(0.5) }
        if Date() < pausedUntil { showStreak = 0; stayBusy(); return }

        // Nothing has moved since the last check and everything has settled: there is nothing to do.
        // A full pass still runs every 2 seconds, to notice changes to the Dock itself.
        let wins = windowList(onScreen)
        let snapshot = Snapshot(wins: wins, autoHide: CoreDockGetAutoHideEnabled(),
                                visible: NSScreen.screens.map { $0.visibleFrame })
        if snapshot != lastSnapshot || NSEvent.pressedMouseButtons & 1 == 1 { stayBusy() }
        lastSnapshot = snapshot
        let now = Date()
        if now >= busyUntil {
            setInterval(0.25)
            if now.timeIntervalSince(lastFullPass) < 2 { return }
        }
        lastFullPass = now

        guard let geo = dockGeometry() else { return }
        rememberNormalFrames(wins, geo)
        let zone = dockZone(geo)
        // The common case first: the steps below talk to other apps, which can be slow to answer.
        if wins.contains(where: { $0.rect.intersects(zone) }) { apply(hide: true) }
        // Windows coming back from minimised/hidden: keep the Dock hidden and re-apply full size.
        let restoring = maximiseHidesDock ? rememberMaximised(wins) : false
        if restoring { stayBusy() }
        var overlapped = restoring || now < keepHiddenUntil
        var seen = Set<Int>()
        let mouseDown = NSEvent.pressedMouseButtons & 1 == 1

        let leaveAlone = updateResized(wins)
        for w in wins {
            seen.insert(w.id)
            if leaveAlone.contains(w.id) { continue }
            // 1. Plain overlap with the Dock's footprint.
            if w.rect.intersects(zone) { overlapped = true; continue }
            // 2. A maximised window that hasn't grown yet: keep Dock hidden.
            if let h = held[w.id] {
                if h.isClose(to: w.rect) {
                    overlapped = true
                    // The app may have clamped the window while the Dock was still on screen.
                    // Once the Dock is really hidden, try again a few times.
                    let tries = heldTries[w.id] ?? 0
                    if maximiseHidesDock, !mouseDown, tries < 25, CoreDockGetAutoHideEnabled() {
                        heldTries[w.id] = tries + 1
                        _ = grow(w, geo)
                    }
                    continue
                } else { held[w.id] = nil; heldTries[w.id] = nil }
            }
            // 3. Window fills the usable area (maximised by any method): hide Dock, grow window.
            if maximiseHidesDock && fillsUsableArea(w.rect, geo.visibleCG) {
                overlapped = true
                // macOS can accept this and still clamp the window while the Dock is on screen, so remember it
                // until its size really changes. Otherwise the Dock would come back and start this all over again.
                if !mouseDown { _ = grow(w, geo) }
                held[w.id] = w.rect
            }
        }
        held = held.filter { seen.contains($0.key) }
        heldTries = heldTries.filter { held[$0.key] != nil }

        if overlapped {
            showStreak = 0
            apply(hide: true)
        } else {
            showStreak += 1
            if showStreak >= 3 { apply(hide: false) }
        }
    }

    private func apply(hide: Bool) {
        if lastApplied == hide, CoreDockGetAutoHideEnabled() == hide { return }
        lastApplied = hide
        setAutoHide(hide)
    }

    /// The only place that changes the Dock. The original setting is on disk exactly while the Dock differs from it.
    private func setAutoHide(_ hide: Bool) {
        let d = UserDefaults.standard
        if hide != originalAutoHide { d.set(originalAutoHide, forKey: Self.savedOriginalKey) }
        if CoreDockGetAutoHideEnabled() != hide {
            CoreDockSetAutoHideEnabled(hide)
            dockChanged = Date()
            guardResized()
        }
        if hide == originalAutoHide { d.removeObject(forKey: Self.savedOriginalKey) }
    }

    private func fillsUsableArea(_ r: CGRect, _ v: CGRect, tol: CGFloat = 10) -> Bool {
        abs(r.minX - v.minX) <= tol && abs(r.minY - v.minY) <= tol &&
        abs(r.maxX - v.maxX) <= tol && abs(r.maxY - v.maxY) <= tol
    }

    // MARK: Windows

    private func onScreenWindows() -> [[String: Any]] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        return CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] ?? []
    }

    /// True during Mission Control, App Exposé and Show Desktop. While one is open, macOS's WindowManager puts up
    /// a screen-sized window at layer 18 or 19 (seen on macOS 27; other versions may differ).
    private func overviewIsOpen(_ list: [[String: Any]]) -> Bool {
        list.contains { w in
            guard w[kCGWindowOwnerName as String] as? String == "WindowManager",
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 18 || layer == 19,
                  let bd = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary) else { return false }
            return NSScreen.screens.contains { $0.frame.size == r.size }
        }
    }

    private func windowList(_ list: [[String: Any]]) -> [Win] {
        var result: [Win] = []
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != myPID,
                  let id = w[kCGWindowNumber as String] as? Int else { continue }
            if let owner = w[kCGWindowOwnerName as String] as? String,
               ["Dock", "Window Server"].contains(owner) { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            guard let bd = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary) else { continue }
            if r.width < 60 || r.height < 40 { continue }
            result.append(Win(id: id, pid: pid, rect: r))
        }
        return result
    }

    // MARK: Restoring windows

    /// Notes each window's frame once it has settled at a size that isn't maximised.
    private func rememberNormalFrames(_ wins: [Win], _ geo: DockGeometry) {
        // While we maximise a window, macOS may stretch it first as the Dock goes. That isn't a size to remember.
        let maximising = Date() < keepHiddenUntil
        for w in wins where !maximising && previousRects[w.id] == w.rect && normalFrames[w.id] != w.rect {
            if !fillsUsableArea(w.rect, geo.visibleCG) && !isFullSize(w.rect) { normalFrames[w.id] = w.rect }
        }
        previousRects = Dictionary(wins.map { ($0.id, $0.rect) }, uniquingKeysWith: { a, _ in a })
        if normalFrames.count > 300 { normalFrames = normalFrames.filter { previousRects[$0.key] != nil } }
    }

    /// As big as a maximised window, wherever it is (you may have dragged it).
    private func isFullSize(_ r: CGRect) -> Bool {
        isMaximised(CGRect(origin: fullRect(for: r).origin, size: r.size)) || isMaximised(r)
    }

    /// Fills the screen, or the part of it beside the Dock (whether or not the Dock is showing right now).
    private func isMaximised(_ r: CGRect) -> Bool {
        r.isClose(to: fullRect(for: r), tol: 12) || r.isClose(to: besideDock(r), tol: 12)
    }

    /// The part of the screen that is left while the Dock shows, whether or not it is showing now.
    private func besideDock(_ r: CGRect) -> CGRect {
        var area = fullRect(for: r)
        guard isOnDockScreen(r) else { return area }
        let t = cachedThickness ?? 0
        switch edge {
        case .bottom: area.size.height -= t
        case .right:  area.size.width -= t
        case .left:   area.size.width -= t; area.origin.x += t
        }
        return area
    }

    /// Whether a title bar double-click is set to maximise (System Settings > Desktop & Dock), and we may handle it.
    private var doubleClickMaximises: Bool {
        guard enabled, maximiseHidesDock else { return false }
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
        return ["Fill", "Maximize"].contains(action)
    }

    /// The maximised window whose title bar is at this point, if any.
    private func maximisedTitleBar(at p: CGPoint) -> Tracked? {
        guard doubleClickMaximises else { return nil }
        return tracked.first { t in
            t.isFull && !t.away && t.lastFrame.contains(p) && p.y - t.lastFrame.minY <= 52
                && titleBarWindow(at: p).map { CFEqual($0, t.ax) } ?? false
        }
    }

    /// Called before the app sees a double-click. Returns true if we handled it and the app shouldn't get it.
    /// We maximise as well as restore: macOS's own "Fill" never undoes itself on a second double-click, and it
    /// makes the window spring back to other sizes after you resize it.
    func takeTitleBarDoubleClick(at p: CGPoint) -> Bool {
        let started = Date()
        guard doubleClickMaximises, let win = titleBarWindow(at: p), isResizable(win) else {
            log("double-click at \(p): left alone (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            return false
        }
        log("double-click at \(p): title bar (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
        DispatchQueue.main.async { [weak self] in self?.toggleMaximise(win) }
        return true
    }

    /// Fallback when clicks aren't being intercepted (the green button option is off).
    private func sawDoubleClick(at p: CGPoint) {
        guard let t = maximisedTitleBar(at: p) else { return }
        // macOS animates "Fill" even if the window is already filled, and would undo us before it finishes.
        // If the app restores the window by itself, leave it alone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            guard let self = self, let f = self.axFrame(t.ax), f.isClose(to: t.lastFrame, tol: 4) else { return }
            self.toggleMaximise(t.ax)
        }
    }

    /// The window whose empty title bar space is at this point, if any. Buttons, tabs and fields don't count:
    /// quickly closing several tabs is a double-click too, and must not resize the window.
    private func titleBarWindow(at p: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        // Ask the app itself: a system-wide lookup can find a see-through overlay that lets clicks pass.
        guard let pid = windowsUnder(p).appPID, pid != myPID,
              AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(p.x), Float(p.y), &hit) == .success,
              let el = hit else { return nil }
        guard let win = axString(el, kAXRoleAttribute) == kAXWindowRole ? el : axElement(el, kAXWindowAttribute),
              let frame = axFrame(win), p.y - frame.minY <= 52 else { return nil }

        // Look at everything in the window under this point, because browsers report just one big group.
        let passive: Set<String> = [kAXGroupRole, kAXToolbarRole, kAXTabGroupRole, kAXSplitGroupRole, kAXStaticTextRole,
                                    kAXScrollAreaRole, "AXWebArea"]
        var queue = axChildren(win), smallest: CGRect?, checked = 0
        let started = Date()
        while let next = queue.popLast() {
            checked += 1
            if checked > 200 || Date().timeIntervalSince(started) > 0.4 { return nil }   // never hold up a click for a busy app
            guard let f = axFrame(next), f.contains(p) else { continue }
            guard let role = axString(next, kAXRoleAttribute), passive.contains(role) else { return nil }
            if f.height < smallest?.height ?? .infinity { smallest = f }
            queue += axChildren(next)
        }
        // Some apps (many built with Electron) don't say what is there, so allow a normal title bar's height.
        let opaque = (smallest?.height ?? 0) > frame.height / 2
        return p.y - frame.minY <= (opaque ? 40 : 52) ? win : nil
    }

    private func isResizable(_ win: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return axString(win, kAXSubroleAttribute) == kAXStandardWindowSubrole && axBool(win, "AXFullScreen") != true
            && AXUIElementIsAttributeSettable(win, kAXSizeAttribute as CFString, &settable) == .success && settable.boolValue
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success ? ref as? String : nil
    }

    private func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let v = ref,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Puts a maximised window back to its earlier size.
    private func restore(_ win: AXUIElement, to earlier: CGRect) {
        let frame = onAScreen(earlier, near: axFrame(win) ?? earlier)
        releases += 1
        let current = releases
        // It was snapped to a half or quarter: snap it back there. macOS only remembers the size before that.
        if let snap = snapCommand(for: win, at: frame) {
            var delay = 0.0
            if dockWasShowing(beside: frame), CoreDockGetAutoHideEnabled(), !otherWindowNeedsDockHidden(besides: win) {
                // Snapping fits the space available now, so the Dock has to be back first.
                pausedUntil = Date().addingTimeInterval(1.2)
                apply(hide: false)
                delay = 0.05
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.releases == current else { return }
                let done = self.press(snap)
                self.log("back to its snapped place: \(done)")
                if !done { self.setFrame(win, frame) }
            }
            return
        }
        // You had resized it while macOS counted it as snapped or filled, so macOS doesn't know this size either.
        if let i = customSized.firstIndex(where: { CFEqual($0, win) }) {
            customSized.remove(at: i)
            if let id = windowID(of: win) { protect(win, id: id, frame: frame) }
            setFrame(win, frame)
            return
        }
        // If macOS filled it, let macOS undo it: that is animated, and it remembers the earlier size itself.
        guard press(untileCommand(for: win)) else { setFrame(win, frame); return }
        for delay in [1.0, 1.3] {   // the animation takes about 0.85 s and ignores us meanwhile
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.releases == current,
                      let now = self.axFrame(win), self.isMaximised(now) else { return }
                self.setFrame(win, frame)   // macOS had nothing smaller to go back to
            }
        }
    }

    /// `frame`, unless the monitor it was on has gone. Then the same size, centred on the screen the window is on now.
    private func onAScreen(_ frame: CGRect, near now: CGRect) -> CGRect {
        if NSScreen.screens.contains(where: { toCG($0.frame).intersects(frame) }) { return frame }
        let area = besideDock(now)
        let w = min(frame.width, area.width), h = min(frame.height, area.height)
        return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
    }

    /// Maximised windows that had a size of your own while macOS counted them as snapped or filled.
    private var customSized: [AXUIElement] = []

    private func windowID(of win: AXUIElement) -> Int? {
        guard let f = axFrame(win) else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(win, &pid)
        return windowList(onScreenWindows()).first { $0.pid == pid && $0.rect.isClose(to: f, tol: 4) }?.id
    }

    private func dockWasShowing(beside frame: CGRect) -> Bool { besideDock(frame).insetBy(dx: -2, dy: -2).contains(frame) }

    /// The Dock's footprint plus the sensitivity margin, without spilling onto a neighbouring screen.
    private func dockZone(_ geo: DockGeometry) -> CGRect { geo.rect.insetBy(dx: -margin, dy: -margin).intersection(geo.screenCG) }

    /// Whether any window apart from this one reaches into the Dock's space.
    private func otherWindowNeedsDockHidden(besides win: AXUIElement) -> Bool {
        guard let id = windowID(of: win), let zone = dockGeometry().map(dockZone) else { return true }
        return windowList(onScreenWindows()).contains { $0.id != id && $0.rect.intersects(zone) }
    }

    private static let snaps: [(name: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat)] = [
        ("_zoomLeft:", 0, 0, 0.5, 1), ("_zoomRight:", 0.5, 0, 0.5, 1),
        ("_zoomTop:", 0, 0, 1, 0.5), ("_zoomBottom:", 0, 0.5, 1, 0.5),
        ("_zoomTopLeft:", 0, 0, 0.5, 0.5), ("_zoomTopRight:", 0.5, 0, 0.5, 0.5),
        ("_zoomBottomLeft:", 0, 0.5, 0.5, 0.5), ("_zoomBottomRight:", 0.5, 0.5, 0.5, 0.5)
    ]

    /// The macOS command that snaps a window to the half or quarter of the screen at `frame`, if it is one.
    private func snapCommand(for win: AXUIElement, at frame: CGRect) -> AXUIElement? {
        for area in [besideDock(frame), fullRect(for: frame)] {
            for s in Self.snaps {
                let r = CGRect(x: area.minX + s.x * area.width, y: area.minY + s.y * area.height,
                               width: s.w * area.width, height: s.h * area.height)
                // The tolerance allows for macOS's optional margins around snapped windows.
                if frame.isClose(to: r, tol: 16) { return windowCommand(s.name, for: win) }
            }
        }
        return nil
    }

    private func protect(_ win: AXUIElement, id: Int, frame: CGRect) {
        resized.removeAll { $0.id == id }
        resized.append(Resized(ax: win, id: id, frame: frame))
        if resized.count > 20 { resized.removeFirst() }
    }

    /// A window macOS filled and you then resized. macOS stretches these again whenever the Dock comes or goes.
    private struct Resized { let ax: AXUIElement; let id: Int; var frame: CGRect; let since = Date() }
    private var resized: [Resized] = []
    private var dockChanged = Date.distantPast

    /// Undoes that stretch straight away. Runs very often, but only for a moment after the Dock changes.
    private func guardResized() {
        guard !resized.isEmpty, Date().timeIntervalSince(dockChanged) < 0.4 else { return }
        for r in resized {
            guard let now = axFrame(r.ax), isMaximised(now) else { continue }
            setFrame(r.ax, r.frame)
            log("undid macOS stretching window \(r.id)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { [weak self] in self?.guardResized() }
    }

    /// Keeps `resized` up to date. Returns the windows to leave alone because macOS may be stretching them now.
    private func updateResized(_ wins: [Win]) -> Set<Int> {
        guard !resized.isEmpty else { return [] }
        if Date().timeIntervalSince(dockChanged) < 0.6 { return Set(resized.map { $0.id }) }
        for w in wins {
            // The window list can lag a little behind a size we have only just set.
            guard let i = resized.firstIndex(where: { $0.id == w.id }), Date().timeIntervalSince(resized[i].since) > 0.5 else { continue }
            if isMaximised(w.rect) { resized.remove(at: i) } else { resized[i].frame = w.rect }
        }
        return []
    }

    // MARK: Dragging a maximised window

    /// Set when you press the mouse on a maximised window's title bar, until it moves or you let go.
    private var dragged: (window: Tracked, from: CGPoint)?

    /// Like macOS does for windows it filled itself: dragging a maximised window gives it back its earlier size.
    private func mouseDragged(to p: CGPoint) {
        guard let d = dragged, hypot(p.x - d.from.x, p.y - d.from.y) > 5, let f = axFrame(d.window.ax) else { return }
        guard f.size.isClose(to: d.window.lastFrame.size) else { dragged = nil; return }   // being resized instead
        guard abs(f.minX - d.window.lastFrame.minX) > 2 || abs(f.minY - d.window.lastFrame.minY) > 2 else { return }
        dragged = nil
        if untileCommand(for: d.window.ax) != nil { return }   // macOS does it for this one
        let size = earlierFrame(of: d.window.ax, now: d.window.lastFrame).size
        // Keep the title bar under the pointer.
        let x = p.x - (p.x - f.minX) / f.width * size.width
        setFrame(d.window.ax, CGRect(x: x, y: f.minY, width: size.width, height: size.height))
        log("dragged a maximised window: back to \(size)")
    }

    /// The size and place a maximised window had before, or a sensible smaller one if we never saw it.
    private func earlierFrame(of win: AXUIElement, now: CGRect) -> CGRect {
        let known = tracked.first { CFEqual($0.ax, win) }
        if let f = known.flatMap({ normalFrames[$0.cgID] }) ?? saved.first(where: { CFEqual($0.0, win) })?.1 { return f }
        return fullRect(for: now).insetBy(dx: now.width * 0.125, dy: now.height * 0.125)
    }

    /// macOS's own Window > Fill command in the window's app, and Move & Resize > Return to Previous Size. Using
    /// them is the only way to get a real macOS maximise. They are nil when they can't be used on this window.
    /// Found by internal name, so any language works. macOS 14 and earlier don't have them.
    private func windowCommand(_ name: String, for win: AXUIElement) -> AXUIElement? {
        guard axBool(win, kAXMainAttribute) == true, let item = windowMenuItem(name, for: win),
              axBool(item, kAXEnabledAttribute) == true else { return nil }
        return item
    }

    private func windowMenuItem(_ name: String, for win: AXUIElement) -> AXUIElement? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(win, &pid) == .success,
              let bar = axElement(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { return nil }
        func named(_ name: String, in items: [AXUIElement]) -> AXUIElement? {
            items.first { axString($0, kAXIdentifierAttribute) == name }
        }
        for menu in axChildren(bar).reversed() {   // the Window menu is near the end
            let items = axChildren(menu).flatMap(axChildren)
            guard let fill = named("_zoomFill:", in: items) else { continue }
            if name == "_zoomFill:" { return fill }
            for item in items {   // the others are in its Move & Resize submenu
                if let found = named(name, in: axChildren(item).flatMap(axChildren)) { return found }
            }
            return nil
        }
        return nil
    }

    private func untileCommand(for win: AXUIElement) -> AXUIElement? { windowCommand("_zoomUntile:", for: win) }

    private func press(_ command: AXUIElement?) -> Bool {
        command.map { AXUIElementPerformAction($0, kAXPressAction as CFString) == .success } ?? false
    }

    private func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else { return [] }
        return ref as? [AXUIElement] ?? []
    }

    /// True for halves and quarters of the screen, which are macOS tiles we should leave alone.
    private func looksTiled(_ r: CGRect, _ full: CGRect) -> Bool {
        func fits(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 12 || abs(a - b / 2) <= 12 }
        return fits(r.width, full.width) && fits(r.height, full.height)
    }

    // MARK: Remembering maximised windows

    /// Full screen below the menu bar, in CG coordinates, for the screen holding most of `rect`.
    private func fullRect(for rect: CGRect) -> CGRect {
        guard let screen = screen(for: rect) else { return rect }
        let f = screen.frame, v = screen.visibleFrame
        let topInset = f.maxY - v.maxY   // menu bar
        return toCG(CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height - topInset))
    }

    /// Converts from AppKit's coordinates (up from the bottom of the main screen) to CG ones (down from its top).
    private func toCG(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - r.maxY, width: r.width, height: r.height)
    }

    /// The screen under the middle of `rect`, or the main one.
    private func screen(for rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { toCG($0.frame).contains(center) } ?? NSScreen.screens.first
    }

    private func isOnDockScreen(_ rect: CGRect) -> Bool {
        guard let dock = dockScreenCG, let screen = screen(for: rect) else { return true }
        return toCG(screen.frame) == dock
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        guard let p = axPoint(el, kAXPositionAttribute), let s = axSize(el, kAXSizeAttribute) else { return nil }
        return CGRect(origin: p, size: s)
    }

    private func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? Bool
    }

    private func axWindow(pid: pid_t, matching rect: CGRect) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else { return nil }
        return windows.first { w in axFrame(w).map { $0.isClose(to: rect, tol: 4) } ?? false }
    }

    /// Follows every window that is maximised to the full screen. If one is minimised or hidden and later
    /// returns at a smaller size (macOS fits it above the Dock because the Dock is showing when you click it
    /// in the Dock), put it back to full size and keep the Dock hidden. Returns true while doing that.
    private func rememberMaximised(_ wins: [Win]) -> Bool {
        guard AXIsProcessTrusted() else { return false }

        // 1. Start following any window that is maximised right now.
        for w in wins where w.rect.isClose(to: fullRect(for: w.rect), tol: 12) {
            if tracked.contains(where: { $0.cgID == w.id }) { continue }
            guard let ax = axWindow(pid: w.pid, matching: w.rect) else { continue }
            if let i = tracked.firstIndex(where: { CFEqual($0.ax, ax) }) {
                tracked[i].cgID = w.id
            } else {
                tracked.append(Tracked(ax: ax, pid: w.pid, cgID: w.id, lastFrame: w.rect))
                if tracked.count > 30 { tracked.removeFirst() }
                log("following maximised window \(w.id) of pid \(w.pid)")
            }
        }

        // 2. Check each followed window.
        var restoring = false
        var i = 0
        while i < tracked.count {
            var t = tracked[i]

            guard let minimised = axBool(t.ax, kAXMinimizedAttribute as String) else {
                t.fails += 1                                   // window closed, or app busy
                if t.fails > 30 { tracked.remove(at: i); continue }
                tracked[i] = t; i += 1; continue
            }
            t.fails = 0

            let appHidden = NSRunningApplication(processIdentifier: t.pid)?.isHidden ?? false
            if minimised || appHidden {
                if !t.away { log("window \(t.cgID) went away (minimised: \(minimised), hidden: \(appHidden))") }
                t.away = true; t.tries = 0
                tracked[i] = t; i += 1; continue
            }

            guard let frame = axFrame(t.ax) else { tracked[i] = t; i += 1; continue }
            let full = fullRect(for: frame)
            let isFull = frame.isClose(to: full, tol: 12)
            t.isFull = isFull

            if t.away {
                // It has just come back.
                if isFull {
                    log("window \(t.cgID) came back already maximised")
                    t.away = false; t.tries = 0
                } else if !isOnDockScreen(frame) {             // nothing to clamp it here, so this is the size it wants
                    tracked.remove(at: i); continue
                } else if t.tries < 40 {                       // about 4 seconds of attempts
                    t.tries += 1
                    restoring = true
                    apply(hide: true)                          // the pinned Dock is what clamps the window
                    setFrame(t.ax, full)
                    log("window \(t.cgID) came back smaller: restoring (attempt \(t.tries))")
                } else {
                    log("window \(t.cgID): gave up restoring")
                    tracked.remove(at: i); continue
                }
            } else if isFull {
                t.stable = 0; t.byMouse = false
            } else {
                // Not maximised any more (you resized or moved it). Forget it once it stays put.
                let mouseDown = NSEvent.pressedMouseButtons & 1 == 1
                if mouseDown { t.byMouse = true }
                if !mouseDown && frame.isClose(to: t.lastFrame, tol: 2) { t.stable += 1 } else { t.stable = 0 }
                // Bringing the Dock back now would make macOS stretch the window again, so wait until you let go.
                // (If the Dock is showing, this window is on another screen and doesn't affect it.)
                if t.byMouse && CoreDockGetAutoHideEnabled() { restoring = true }
                if t.stable >= (t.byMouse ? 2 : 6) {
                    if t.byMouse && !looksTiled(frame, full) && !isMaximised(frame) {
                        if untileCommand(for: t.ax) != nil {
                            protect(t.ax, id: t.cgID, frame: frame)
                        }
                    }
                    log("window \(t.cgID) is no longer maximised: forgetting")
                    tracked.remove(at: i); continue
                }
            }
            t.lastFrame = frame
            tracked[i] = t; i += 1
        }
        return restoring
    }

    // MARK: Growing maximised windows (needs Accessibility)

    /// Stretch the window out to the screen edge the Dock was occupying. Returns true if it worked.
    private func grow(_ w: Win, _ geo: DockGeometry) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var target = w.rect
        switch geo.edge {
        case .bottom: target.size.height = geo.screenCG.maxY - w.rect.minY
        case .right:  target.size.width = geo.screenCG.maxX - w.rect.minX
        case .left:
            target.origin.x = geo.screenCG.minX
            target.size.width = w.rect.maxX - geo.screenCG.minX
        }
        if target.isClose(to: w.rect, tol: 2) { return true }   // already full size
        let app = AXUIElementCreateApplication(w.pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else { return false }
        for win in windows {
            guard let p = axPoint(win, kAXPositionAttribute), let s = axSize(win, kAXSizeAttribute) else { continue }
            guard CGRect(origin: p, size: s).isClose(to: w.rect, tol: 3) else { continue }
            var pos = target.origin, size = target.size
            if geo.edge == .left, let pv = AXValueCreate(.cgPoint, &pos) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv)
            }
            guard let sv = AXValueCreate(.cgSize, &size) else { return false }
            return AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv) == .success
        }
        return false
    }

    private func axPoint(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let v = ref,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    private func axSize(_ el: AXUIElement, _ attr: String) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let v = ref,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    // MARK: Green button maximise (called by GreenButtonHandler)

    func toggleMaximise(_ win: AXUIElement) {
        guard let cur = axFrame(win), let screen = screen(for: cur) else { return }
        _ = dockGeometry()   // the Dock may have moved to another screen
        let full = fullRect(for: cur), usable = toCG(screen.visibleFrame)
        // On a screen without the Dock there is nothing to hide.
        let useDockSpace = maximiseHidesDock && enabled && isOnDockScreen(cur)
        let target = useDockSpace ? full : usable

        let isMax = isMaximised(cur) || cur.isClose(to: usable, tol: 12)
        resized.removeAll { CFEqual($0.ax, win) }   // you want a new size now, so stop protecting the old one
        if isMax {
            let back = earlierFrame(of: win, now: cur)
            saved.removeAll { CFEqual($0.0, win) }
            tracked.removeAll { CFEqual($0.ax, win) }
            keepHiddenUntil = .distantPast
            bringForward(win)
            restore(win, to: back)
        } else {
            releases += 1
            let earlier = isFullSize(cur) ? earlierFrame(of: win, now: cur) : cur
            saved.removeAll { CFEqual($0.0, win) }
            saved.append((win, earlier))
            if let id = windowID(of: win) { normalFrames[id] = earlier }
            if saved.count > 40 { saved.removeFirst() }
            let dockShowing = !CoreDockGetAutoHideEnabled()
            if useDockSpace {
                // Hide the Dock first: while it is on screen, macOS limits the window to the area above it.
                keepHiddenUntil = Date().addingTimeInterval(1.5)
                apply(hide: true)
            }
            bringForward(win)
            let current = releases
            // With the Dock still going away, wait a moment so the window grows once instead of in two jumps.
            DispatchQueue.main.asyncAfter(deadline: .now() + (useDockSpace && dockShowing ? 0.12 : 0)) { [weak self] in
                guard let self = self, self.releases == current else { return }
                self.customSized.removeAll { CFEqual($0, win) }
                if !self.isFullSize(cur), self.untileCommand(for: win) != nil {
                    self.customSized.append(win)
                    if self.customSized.count > 20 { self.customSized.removeFirst() }
                }
                self.fill(win, target, release: current, triesLeft: 8)
            }
        }
        showStreak = 0
        wake()
    }

    /// Commands act on the main window of the app in front, so make sure that is this one.
    private func bringForward(_ win: AXUIElement) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(win, &pid) == .success, let app = NSRunningApplication(processIdentifier: pid) else { return }
        if axBool(win, kAXMainAttribute) != true { AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue) }
        if !app.isActive {
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            app.activate(options: [])
        }
    }

    /// Lets macOS maximise the window, so it is a real maximise: dragging it gives back its old size, and the menu
    /// bar darkens. Apps without that command get resized by us instead.
    private func fill(_ win: AXUIElement, _ target: CGRect, release: Int, triesLeft: Int) {
        let native = press(windowCommand("_zoomFill:", for: win))
        if !native && triesLeft > 0 && windowMenuItem("_zoomFill:", for: win) != nil {   // the app is still coming to the front
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self, self.releases == release else { return }
                self.fill(win, target, release: release, triesLeft: triesLeft - 1)
            }
            return
        }
        log("maximise: \(native ? "macOS fill" : "resized by us")")
        if !native { setFrame(win, target) }
        // Check it got there, once any animation has ended.
        for delay in native ? [1.0, 1.4] : [0.13, 0.4, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.releases == release,
                      self.saved.contains(where: { CFEqual($0.0, win) }),   // still maximised, not restored
                      let now = self.axFrame(win), !now.isClose(to: target, tol: 4) else { return }
                self.log("maximise ended at \(now): correcting")
                self.setFrame(win, target)
            }
        }
    }

    /// macOS's own full screen, in its own space.
    func enterFullScreen(_ win: AXUIElement) {
        releases += 1
        let result = AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanTrue)
        if result != .success, let button = axElement(win, kAXFullScreenButtonAttribute) {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
        }
        log("full screen: \(result.rawValue)")
    }

    private func setFrame(_ win: AXUIElement, _ r: CGRect) {
        var pos = r.origin, size = r.size
        if let pv = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv) }
        if let sv = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv) }
    }

    // MARK: Dock geometry

    private var edge: DockEdge {
        let raw = dockDefaults?.string(forKey: "orientation") ?? "bottom"
        return DockEdge(rawValue: raw) ?? .bottom
    }

    private func dockGeometry() -> DockGeometry? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        let edge = self.edge

        func toCG(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX, y: primary.frame.height - r.maxY, width: r.width, height: r.height)
        }
        let strip = dockStrip()
        // The Dock can be on any screen. While hidden it waits just past that screen's edge.
        func distance(_ s: NSScreen, _ d: CGRect) -> CGFloat {
            let f = toCG(s.frame)
            switch edge {
            case .bottom: return f.minX <= d.midX && d.midX <= f.maxX ? abs(f.maxY - d.minY) : .infinity
            case .left:   return f.minY <= d.midY && d.midY <= f.maxY ? abs(f.minX - d.maxX) : .infinity
            case .right:  return f.minY <= d.midY && d.midY <= f.maxY ? abs(f.maxX - d.minX) : .infinity
            }
        }
        var dockScreen = strip.flatMap { d in
            screens.filter { distance($0, d).isFinite }.min { distance($0, d) < distance($1, d) }
        } ?? screens.first { toCG($0.frame) == dockScreenCG } ?? primary
        var measured: CGFloat?
        for s in screens {
            let f = s.frame, v = s.visibleFrame
            let t: CGFloat
            switch edge {
            case .bottom: t = v.minY - f.minY
            case .left:   t = v.minX - f.minX
            case .right:  t = f.maxX - v.maxX
            }
            if t > 8 { dockScreen = s; measured = t; break }
        }
        if let m = measured, lastApplied != true { cachedThickness = m }

        var tile = dockDefaults?.double(forKey: "tilesize") ?? 0
        if tile <= 0 { tile = 64 }
        let thickness = measured ?? cachedThickness ?? (CGFloat(tile) + 30)

        let f = dockScreen.frame
        dockScreenCG = toCG(f)
        let axLength = strip.map { edge == .bottom ? $0.width : $0.height }
        var rectNS: CGRect
        switch edge {
        case .bottom:
            let w = min(f.width, axLength.map { $0 + 24 } ?? f.width * 0.7)
            rectNS = CGRect(x: f.midX - w / 2, y: f.minY, width: w, height: thickness)
        case .left:
            let h = min(f.height, axLength.map { $0 + 24 } ?? f.height * 0.7)
            rectNS = CGRect(x: f.minX, y: f.midY - h / 2, width: thickness, height: h)
        case .right:
            let h = min(f.height, axLength.map { $0 + 24 } ?? f.height * 0.7)
            rectNS = CGRect(x: f.maxX - thickness, y: f.midY - h / 2, width: thickness, height: h)
        }
        return DockGeometry(rect: toCG(rectNS), visibleCG: toCG(dockScreen.visibleFrame),
                            screenCG: toCG(f), edge: edge)
    }

    /// The Dock's strip of icons.
    private func dockStrip() -> CGRect? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success,
              let items = children as? [AXUIElement] else { return nil }
        for item in items {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(item, kAXRoleAttribute as CFString, &role)
            guard (role as? String) == kAXListRole, let frame = axFrame(item) else { continue }
            return frame
        }
        return nil
    }
}

extension CGSize {
    func isClose(to o: CGSize, tol: CGFloat = 2) -> Bool { abs(width - o.width) <= tol && abs(height - o.height) <= tol }
}

extension CGRect {
    func isClose(to o: CGRect, tol: CGFloat = 2) -> Bool {
        abs(minX - o.minX) <= tol && abs(minY - o.minY) <= tol &&
        abs(width - o.width) <= tol && abs(height - o.height) <= tol
    }
}

// MARK: - Green button interception

/// Watches left clicks; when one lands on a window's green button, swallows it and
/// asks the monitor to maximise/restore the window instead of entering fullscreen.
final class GreenButtonHandler {
    var onMaximise: ((AXUIElement) -> Void)?
    /// Shift-click. Returns false if that isn't wanted, and then it counts as a normal click.
    var onShiftClick: ((AXUIElement) -> Bool)?
    /// Offered each double-click first. Returns true to keep it from the app.
    var onDoubleClick: ((CGPoint) -> Bool)?
    var wantsActive = false { didSet { refresh() } }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?
    private var swallowNextUp = false

    func refresh() {
        retryTimer?.invalidate(); retryTimer = nil
        guard wantsActive else { stop(); return }
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        startIfPossible()
        if tap == nil {   // permission not granted yet: keep trying until it is
            retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
                self?.startIfPossible()
                if self?.tap != nil { t.invalidate() }
            }
        }
    }

    private func startIfPossible() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<GreenButtonHandler>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type, event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: mask,
                                        callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        tap = t
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    private func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil; swallowNextUp = false
    }

    /// Clicks on our own Settings window need no help (and asking ourselves about it could stall).
    private func isOwnWindow(_ p: CGPoint) -> Bool {
        NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
            && NSApp.window(withWindowNumber: windowNumber(at: p)) != nil
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        case .leftMouseDown:
            swallowNextUp = false
            // Option-click keeps the normal macOS behaviour.
            if event.flags.contains(.maskAlternate) || isOwnWindow(event.location) { return pass }
            if event.getIntegerValueField(.mouseEventClickState) == 2, onDoubleClick?(event.location) == true {
                swallowNextUp = true
                return nil
            }
            if let win = greenButtonWindow(at: event.location) {
                swallowNextUp = true
                let shift = event.flags.contains(.maskShift)
                DispatchQueue.main.async { [weak self] in
                    if shift, self?.onShiftClick?(win) == true { return }
                    self?.onMaximise?(win)
                }
                return nil
            }
            return pass
        case .leftMouseUp:
            if swallowNextUp { swallowNextUp = false; return nil }
            return pass
        default:
            return pass
        }
    }

    private func isGreen(_ e: AXUIElement) -> Bool {
        var sub: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &sub)
        guard let subrole = sub as? String else { return false }
        return subrole == "AXFullScreenButton" || subrole == "AXZoomButton"
    }

    private func greenButtonWindow(at point: CGPoint) -> AXUIElement? {
        let under = windowsUnder(point)
        guard under.near else { return nil }
        var found: AXUIElement?
        var el: AXUIElement?
        // Try the system-wide lookup first, then ask the window's own app (more reliable for some apps).
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
                                            Float(point.x), Float(point.y), &el) == .success,
           let e = el, isGreen(e) { found = e }
        if found == nil, let pid = under.appPID {
            var el2: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid),
                                                Float(point.x), Float(point.y), &el2) == .success,
               let e = el2, isGreen(e) { found = e }
        }
        guard let button = found else { return nil }
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(button, kAXWindowAttribute as CFString, &winRef) == .success,
              let w = winRef else { return nil }
        let win = w as! AXUIElement
        // A window already in native fullscreen: let the click through so it can exit.
        var fs: CFTypeRef?
        AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fs)
        if (fs as? Bool) == true { return nil }
        return win
    }
}

// MARK: - What is under the pointer

/// The window that a click at this point goes to, according to macOS (0 if none). It sees past overlays that let
/// clicks through, and stops at menus and panels in front.
private func windowNumber(at p: CGPoint) -> Int {
    guard let primary = NSScreen.screens.first else { return 0 }
    return NSWindow.windowNumber(at: NSPoint(x: p.x, y: primary.frame.height - p.y), belowWindowWithWindowNumber: 0)
}

/// The app whose ordinary window is under the point. Clicks wait for this, so it avoids asking other apps anything:
/// `near` is false for almost every click, and then the slower Accessibility lookups are skipped.
private func windowsUnder(_ point: CGPoint) -> (near: Bool, appPID: pid_t?) {
    let number = windowNumber(at: point)
    guard number > 0, let id = CGWindowID(exactly: number),
          let w = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
          w[kCGWindowLayer as String] as? Int == 0,
          let pid = w[kCGWindowOwnerPID as String] as? Int32,
          let bd = w[kCGWindowBounds as String] as? [String: Any],
          let r = CGRect(dictionaryRepresentation: bd as CFDictionary) else { return (false, nil) }
    // The green button is within the top corner (the right-hand one in right-to-left languages).
    return (point.y - r.minY < 70 && (point.x - r.minX < 130 || r.maxX - point.x < 130), pid)
}

// MARK: - Menu rows that stay open when clicked

/// A menu row drawn by hand. Because it is a custom view with no action, clicking it does not
/// dismiss the menu, so several options can be toggled in a row.
final class ToggleRowView: NSView {
    private let title: () -> String
    private let isOn: () -> Bool
    private let isEnabled: () -> Bool
    private let showsCheck: Bool
    private let onToggle: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }

    static let font = NSFont.menuFont(ofSize: 0)

    static func width(for text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + 54
    }

    init(minWidth: CGFloat, showsCheck: Bool, title: @escaping () -> String,
         isOn: @escaping () -> Bool, isEnabled: @escaping () -> Bool, onToggle: @escaping () -> Void) {
        self.title = title; self.isOn = isOn; self.isEnabled = isEnabled; self.showsCheck = showsCheck; self.onToggle = onToggle
        super.init(frame: NSRect(x: 0, y: 0, width: minWidth, height: 22))
        autoresizingMask = [.width]
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let enabled = isEnabled(), lit = hovering && enabled
        if lit {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        let color: NSColor = !enabled ? .disabledControlTextColor : lit ? .selectedMenuItemTextColor : .labelColor
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let text = title() as NSString
        let h = text.size(withAttributes: attrs).height
        let y = (bounds.height - h) / 2
        if showsCheck && isOn() { ("✓" as NSString).draw(at: NSPoint(x: 13, y: y), withAttributes: attrs) }
        text.draw(at: NSPoint(x: 29, y: y), withAttributes: attrs)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        guard isEnabled() else { return }
        onToggle()
        // Switching one option can enable or disable another.
        enclosingMenuItem?.menu?.items.forEach { $0.view?.needsDisplay = true }
    }
}

// MARK: - App delegate / menu bar UI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let monitor = DockMonitor()
    private let greenHandler = GreenButtonHandler()
    private var statusItem: NSStatusItem!
    private var signalSources: [DispatchSourceSignal] = []
    private var settingsWindow: NSWindow?
    /// Updates each control in the Settings window to match the real settings.
    private var refreshers: [() -> Void] = []
    private let sensitivities: [(String, CGFloat)] = [
        ("Exact edge (0 pt)", 0), ("Low (8 pt)", 8), ("Medium (20 pt)", 20),
        ("High (40 pt)", 40), ("Very high (80 pt)", 80)
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "DockDipper") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "Dock"
            }
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        if !AXIsProcessTrusted(), !UserDefaults.standard.bool(forKey: "askedAX") {
            UserDefaults.standard.set(true, forKey: "askedAX")
            requestAccessibility()
        }
        monitor.start()
        monitor.updateHoverMenu()
        greenHandler.onMaximise = { [weak self] win in self?.monitor.toggleMaximise(win) }
        greenHandler.onShiftClick = { [weak self] win in
            guard let monitor = self?.monitor, monitor.shiftFullScreen else { return false }
            monitor.enterFullScreen(win)
            return true
        }
        greenHandler.onDoubleClick = { [weak self] p in self?.monitor.takeTitleBarDoubleClick(at: p) ?? false }
        greenHandler.wantsActive = monitor.greenButtonMaximise

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.monitor.restoreOriginal(); exit(0) }
            src.resume()
            signalSources.append(src)
        }

        addKeyboardShortcuts()
        // Show Settings whenever you open the app, but not when macOS opens it for you at login.
        if !openedAtLogin { openSettings() }
    }

    /// You opened the app while it was already running. The menu bar icon may be hidden, so show Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) { refreshSettings() }

    private var openedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    // MARK: Settings window

    @objc private func openSettings() {
        if settingsWindow == nil { settingsWindow = makeSettingsWindow() }
        refreshSettings()
        if settingsWindow?.isVisible == false { settingsWindow?.center() }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func refreshSettings() {
        refreshers.forEach { $0() }
        // Permission buttons come and go, so fit the window around what is showing, keeping its top edge still.
        guard let w = settingsWindow, let size = w.contentView?.fittingSize else { return }
        let top = w.frame.maxY
        w.setContentSize(size)
        w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: top))
    }

    private func makeSettingsWindow() -> NSWindow {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)

        func checkbox(_ title: String, _ sel: Selector, enabled: @escaping () -> Bool = { true },
                      _ isOn: @escaping () -> Bool) {
            let box = NSButton(checkboxWithTitle: title, target: self, action: sel)
            stack.addArrangedSubview(box)
            refreshers.append { box.state = isOn() ? .on : .off; box.isEnabled = enabled() }
        }
        func permission(_ title: String, _ sel: Selector, _ isNeeded: @escaping () -> Bool) {
            let button = NSButton(title: title, target: self, action: sel)
            stack.addArrangedSubview(button)
            refreshers.append { button.isHidden = !isNeeded() }
        }

        checkbox("Dock Hiding", #selector(toggleEnabled)) { [unowned self] in self.monitor.enabled }
        checkbox("Maximising Hides Dock and Takes Up Full Screen Height", #selector(toggleMaxHides)) {
            [unowned self] in self.monitor.maximiseHidesDock
        }
        checkbox("Green Button Maximises Instead of Fullscreen", #selector(toggleGreen)) {
            [unowned self] in self.monitor.greenButtonMaximise
        }
        checkbox("Shift-click Green Button for Full Screen", #selector(toggleShift),
                 enabled: { [unowned self] in self.monitor.greenButtonMaximise }) {
            [unowned self] in self.monitor.shiftFullScreen
        }
        checkbox("Hide Green Button Hover Menu (Reopen Apps to Apply)", #selector(toggleHoverMenu),
                 enabled: { [unowned self] in self.monitor.greenButtonMaximise }) {
            [unowned self] in self.monitor.hideHoverMenu
        }
        checkbox("Launch at Login", #selector(toggleLogin)) { SMAppService.mainApp.status == .enabled }

        let popup = NSPopUpButton()
        popup.addItems(withTitles: sensitivities.map { $0.0 })
        popup.target = self
        popup.action = #selector(pickSensitivity(_:))
        popup.setAccessibilityLabel("Sensitivity")
        stack.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "Sensitivity:"), popup]))
        refreshers.append { [unowned self] in
            popup.selectItem(at: self.sensitivities.firstIndex { $0.1 == self.monitor.margin } ?? -1)
        }

        permission("Grant Accessibility Access…", #selector(openAX)) { !AXIsProcessTrusted() }
        permission("Grant Input Monitoring Access…", #selector(openInputMonitoring)) { [unowned self] in
            self.monitor.greenButtonMaximise && !CGPreflightListenEventAccess()
        }
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(NSButton(title: "Quit DockDipper", target: self, action: #selector(quit)))

        for view in stack.arrangedSubviews {
            view.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor, constant: -24).isActive = true
        }

        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "DockDipper Settings"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.contentView = stack
        return window
    }

    /// Menu bar apps have no menus of their own, so Command-W and Command-Q need adding by hand.
    private func addKeyboardShortcuts() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: "Quit DockDipper", action: #selector(quit), keyEquivalent: "q").target = self
        let item = NSMenuItem()
        item.submenu = menu
        let bar = NSMenu()
        bar.addItem(item)
        NSApp.mainMenu = bar
    }

    @objc private func pickSensitivity(_ sender: NSPopUpButton) {
        guard sensitivities.indices.contains(sender.indexOfSelectedItem) else { return }
        monitor.margin = sensitivities[sender.indexOfSelectedItem].1
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.restoreOriginal()
        // Leave the hover menu hidden when logging out or shutting down, for apps that open before us next time.
        let event = NSAppleEventManager.shared().currentAppleEvent
        if event?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) == nil { monitor.updateHoverMenu(quitting: true) }
    }

    private func requestAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        func add(_ title: String, _ sel: Selector, on: Bool? = nil, key: String = "") {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            item.target = self
            if let on = on { item.state = on ? .on : .off }
            menu.addItem(item)
        }

        // Toggle rows are custom views, so the menu stays open while you flip several of them.
        let widest = ToggleRowView.width(for: "Maximising Hides Dock and Takes Up Full Screen Height")
        func addToggle(check: Bool = true, title: @escaping () -> String,
                       isOn: @escaping () -> Bool, isEnabled: @escaping () -> Bool = { true },
                       action: @escaping () -> Void) {
            let item = NSMenuItem()
            item.view = ToggleRowView(minWidth: widest, showsCheck: check, title: title, isOn: isOn,
                                      isEnabled: isEnabled, onToggle: action)
            menu.addItem(item)
        }

        addToggle(check: false,
                  title: { [unowned self] in self.monitor.enabled ? "Dock Hiding: ON" : "Dock Hiding: OFF" },
                  isOn: { [unowned self] in self.monitor.enabled },
                  action: { [unowned self] in self.toggleEnabled() })
        addToggle(title: { "Maximising Hides Dock and Takes Up Full Screen Height" },
                  isOn: { [unowned self] in self.monitor.maximiseHidesDock },
                  action: { [unowned self] in self.toggleMaxHides() })
        addToggle(title: { "Green Button Maximises Instead of Fullscreen" },
                  isOn: { [unowned self] in self.monitor.greenButtonMaximise },
                  action: { [unowned self] in self.toggleGreen() })
        addToggle(title: { "Shift-click Green Button for Full Screen" },
                  isOn: { [unowned self] in self.monitor.shiftFullScreen },
                  isEnabled: { [unowned self] in self.monitor.greenButtonMaximise },
                  action: { [unowned self] in self.toggleShift() })
        addToggle(title: { "Hide Green Button Hover Menu (Reopen Apps to Apply)" },
                  isOn: { [unowned self] in self.monitor.hideHoverMenu },
                  isEnabled: { [unowned self] in self.monitor.greenButtonMaximise },
                  action: { [unowned self] in self.toggleHoverMenu() })
        if monitor.greenButtonMaximise && !CGPreflightListenEventAccess() {
            add("Grant Input Monitoring Access…", #selector(openInputMonitoring))
        }
        menu.addItem(.separator())

        let sens = NSMenuItem(title: "Sensitivity", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (title, value) in sensitivities {
            let item = NSMenuItem(title: title, action: #selector(setSensitivity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = (monitor.margin == value) ? .on : .off
            sub.addItem(item)
        }
        sens.submenu = sub
        menu.addItem(sens)

        addToggle(title: { "Launch at Login" },
                  isOn: { SMAppService.mainApp.status == .enabled },
                  action: { [unowned self] in self.toggleLogin() })

        if !AXIsProcessTrusted() {
            add("Grant Accessibility Access…", #selector(openAX))
        }
        menu.addItem(.separator())
        add("Settings…", #selector(openSettings), key: ",")
        add("Quit DockDipper", #selector(quit), key: "q")
    }

    @objc private func toggleEnabled() { monitor.enabled.toggle(); refreshSettings() }
    @objc private func toggleMaxHides() { monitor.maximiseHidesDock.toggle(); refreshSettings() }
    @objc private func toggleGreen() {
        monitor.greenButtonMaximise.toggle()
        greenHandler.wantsActive = monitor.greenButtonMaximise
        if monitor.greenButtonMaximise && !AXIsProcessTrusted() { requestAccessibility() }
        refreshSettings()
    }
    @objc private func toggleShift() { monitor.shiftFullScreen.toggle(); refreshSettings() }
    @objc private func toggleHoverMenu() { monitor.hideHoverMenu.toggle(); refreshSettings() }
    @objc private func setSensitivity(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? CGFloat { monitor.margin = v }
        refreshSettings()
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("Launch at login failed: \(error)") }
        refreshSettings()
    }
    @objc private func openAX() {
        requestAccessibility()   // registers DockDipper in the list so it only needs switching on
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func openInputMonitoring() {
        _ = CGRequestListenEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
