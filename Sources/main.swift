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

struct Win {
    let id: Int
    let pid: pid_t
    let rect: CGRect
}

// MARK: - Monitor

final class DockMonitor {
    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "enabled")
            if enabled { tick() } else { restoreOriginal() }
        }
    }
    var margin: CGFloat {
        didSet { UserDefaults.standard.set(Double(margin), forKey: "margin"); tick() }
    }
    var maximiseHidesDock: Bool {
        didSet {
            UserDefaults.standard.set(maximiseHidesDock, forKey: "maximiseHidesDock")
            if !maximiseHidesDock { held.removeAll() }
            showStreak = 0; tick()
        }
    }
    var greenButtonMaximise: Bool {
        didSet { UserDefaults.standard.set(greenButtonMaximise, forKey: "greenButtonMaximise") }
    }
    /// Frames of windows before we maximised them, so a second click can restore them.
    private var saved: [(AXUIElement, CGRect)] = []

    /// Your own Dock auto-hide setting, put back on quit. It is also saved to disk whenever we have changed
    /// the Dock away from it, so it survives a crash or force quit (see `setAutoHide`).
    private let originalAutoHide: Bool
    private static let savedOriginalKey = "originalAutoHide"
    private var lastApplied: Bool?
    private var showStreak = 0
    private var timer: Timer?
    private let myPID = ProcessInfo.processInfo.processIdentifier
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

    private var cachedThickness: CGFloat? {
        get { let v = UserDefaults.standard.double(forKey: "dockThickness"); return v > 0 ? CGFloat(v) : nil }
        set { UserDefaults.standard.set(Double(newValue ?? 0), forKey: "dockThickness") }
    }

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["enabled": true, "margin": 0.0, "maximiseHidesDock": true, "greenButtonMaximise": false])
        enabled = d.bool(forKey: "enabled")
        margin = CGFloat(d.double(forKey: "margin"))
        maximiseHidesDock = d.bool(forKey: "maximiseHidesDock")
        greenButtonMaximise = d.bool(forKey: "greenButtonMaximise")
        // A saved value means the last run ended without restoring the Dock, so trust it over the current state.
        originalAutoHide = d.object(forKey: Self.savedOriginalKey) as? Bool ?? CoreDockGetAutoHideEnabled()
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.03
        RunLoop.main.add(timer!, forMode: .common)

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.showStreak = 0; self?.tick()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.tick() }
        if enabled { tick() } else { restoreOriginal() }
    }

    func restoreOriginal() {
        setAutoHide(originalAutoHide)
        lastApplied = nil
        showStreak = 0
        held.removeAll()
    }

    // MARK: Core logic

    func tick() {
        guard enabled, let geo = dockGeometry() else { return }
        let zone = geo.rect.insetBy(dx: -margin, dy: -margin)
        let wins = windowList()
        // Windows coming back from minimised/hidden: keep the Dock hidden and re-apply full size.
        let restoring = maximiseHidesDock ? rememberMaximised(wins) : false
        var overlapped = restoring
        var seen = Set<Int>()

        for w in wins {
            seen.insert(w.id)
            // 1. Plain overlap with the Dock's footprint.
            if w.rect.intersects(zone) { overlapped = true; continue }
            // 2. A maximised window we already tried (and failed) to grow: keep Dock hidden.
            if let h = held[w.id] {
                if h.isClose(to: w.rect) {
                    overlapped = true
                    // The app may have clamped the window while the Dock was still on screen.
                    // Once the Dock is really hidden, try again a few times.
                    let tries = heldTries[w.id] ?? 0
                    if maximiseHidesDock, tries < 25, CoreDockGetAutoHideEnabled() {
                        heldTries[w.id] = tries + 1
                        _ = grow(w, geo)
                    }
                    continue
                } else { held[w.id] = nil; heldTries[w.id] = nil }
            }
            // 3. Window fills the usable area (maximised by any method): hide Dock, grow window.
            if maximiseHidesDock && fillsUsableArea(w.rect, geo.visibleCG) {
                overlapped = true
                if !grow(w, geo) { held[w.id] = w.rect }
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
        if CoreDockGetAutoHideEnabled() != hide { CoreDockSetAutoHideEnabled(hide) }
        if hide == originalAutoHide { d.removeObject(forKey: Self.savedOriginalKey) }
    }

    private func fillsUsableArea(_ r: CGRect, _ v: CGRect, tol: CGFloat = 10) -> Bool {
        abs(r.minX - v.minX) <= tol && abs(r.minY - v.minY) <= tol &&
        abs(r.maxX - v.maxX) <= tol && abs(r.maxY - v.maxY) <= tol
    }

    // MARK: Windows

    private func windowList() -> [Win] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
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

    // MARK: Remembering maximised windows

    /// Full screen below the menu bar, in CG coordinates, for the screen holding most of `rect`.
    private func fullRect(for rect: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first else { return rect }
        func toCG(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX, y: primary.frame.height - r.maxY, width: r.width, height: r.height)
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let screen = NSScreen.screens.first { toCG($0.frame).contains(center) } ?? primary
        let f = screen.frame, v = screen.visibleFrame
        let topInset = f.maxY - v.maxY   // menu bar
        return toCG(CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height - topInset))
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

            if t.away {
                // It has just come back.
                if isFull {
                    log("window \(t.cgID) came back already maximised")
                    t.away = false; t.tries = 0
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
                t.stable = 0
            } else {
                // Not maximised any more (you resized or moved it). Forget it once it stays put.
                if frame.isClose(to: t.lastFrame, tol: 2) { t.stable += 1 } else { t.stable = 0 }
                if t.stable >= 6 {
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
        guard let p = axPoint(win, kAXPositionAttribute), let sz = axSize(win, kAXSizeAttribute),
              let primary = NSScreen.screens.first else { return }
        let cur = CGRect(origin: p, size: sz)
        func toCG(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX, y: primary.frame.height - r.maxY, width: r.width, height: r.height)
        }
        let center = CGPoint(x: cur.midX, y: cur.midY)
        let screen = NSScreen.screens.first { toCG($0.frame).contains(center) } ?? primary
        let f = screen.frame, v = screen.visibleFrame
        let topInset = f.maxY - v.maxY                        // menu bar
        let full = toCG(CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height - topInset))
        let usable = toCG(v)
        let target = maximiseHidesDock ? full : usable

        let isMax = cur.isClose(to: full, tol: 12) || cur.isClose(to: usable, tol: 12)
        if isMax {
            var back = saved.first { CFEqual($0.0, win) }?.1
            if back == nil {
                let w = target.width * 0.75, h = target.height * 0.75
                back = CGRect(x: target.midX - w / 2, y: target.midY - h / 2, width: w, height: h)
            }
            saved.removeAll { CFEqual($0.0, win) }
            setFrame(win, back!)
        } else {
            saved.removeAll { CFEqual($0.0, win) }
            saved.append((win, cur))
            if saved.count > 40 { saved.removeFirst() }
            if maximiseHidesDock && enabled {
                // Hide the Dock first: while it is on screen, macOS limits the window to the area above it.
                apply(hide: true)
            }
            setFrame(win, target)
            if maximiseHidesDock {
                // Re-apply once the Dock has finished disappearing, in case the app clamped the first attempt.
                for delay in [0.15, 0.4, 0.8, 1.4] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self = self,
                              self.saved.contains(where: { CFEqual($0.0, win) }),   // still maximised, not restored
                              let p = self.axPoint(win, kAXPositionAttribute),
                              let s = self.axSize(win, kAXSizeAttribute),
                              !CGRect(origin: p, size: s).isClose(to: target, tol: 4) else { return }
                        self.setFrame(win, target)
                    }
                }
            }
        }
        showStreak = 0
        tick()
    }

    private func setFrame(_ win: AXUIElement, _ r: CGRect) {
        var pos = r.origin, size = r.size
        if let pv = AXValueCreate(.cgPoint, &pos) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv) }
        if let sv = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv) }
    }

    // MARK: Dock geometry

    private var edge: DockEdge {
        let raw = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom"
        return DockEdge(rawValue: raw) ?? .bottom
    }

    private func dockGeometry() -> DockGeometry? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        let edge = self.edge

        var dockScreen = primary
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

        var tile = UserDefaults(suiteName: "com.apple.dock")?.double(forKey: "tilesize") ?? 0
        if tile <= 0 { tile = 64 }
        let thickness = measured ?? cachedThickness ?? (CGFloat(tile) + 30)

        let f = dockScreen.frame
        let axLength = dockStripLength()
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
        func toCG(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX, y: primary.frame.height - r.maxY, width: r.width, height: r.height)
        }
        return DockGeometry(rect: toCG(rectNS), visibleCG: toCG(dockScreen.visibleFrame),
                            screenCG: toCG(f), edge: edge)
    }

    private func dockStripLength() -> CGFloat? {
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
            guard (role as? String) == kAXListRole, let s = axSize(item, kAXSizeAttribute) else { continue }
            return edge == .bottom ? s.width : s.height
        }
        return nil
    }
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
    var wantsActive = false { didSet { refresh() } }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retryTimer: Timer?
    private var swallowNextUp = false

    /// Human-readable state, shown in the menu so a silent failure is visible.
    var status: String {
        if tap != nil { return "Green button: active" }
        if !AXIsProcessTrusted() { return "Green button: waiting for Accessibility permission" }
        if !CGPreflightListenEventAccess() { return "Green button: waiting for Input Monitoring permission" }
        return "Green button: could not start (re-add DockDipper in Privacy settings)"
    }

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
        // Never let an unresponsive app stall every click on the system.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
    }

    private func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil; swallowNextUp = false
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
            if event.flags.contains(.maskAlternate) { return pass }
            if let win = greenButtonWindow(at: event.location) {
                swallowNextUp = true
                DispatchQueue.main.async { [weak self] in self?.onMaximise?(win) }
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

    /// PID of the frontmost normal window under the point (CGWindowList is ordered front to back).
    private func topWindowPID(at point: CGPoint) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let bd = w[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  r.contains(point) else { continue }
            return pid
        }
        return nil
    }

    private func greenButtonWindow(at point: CGPoint) -> AXUIElement? {
        var found: AXUIElement?
        var el: AXUIElement?
        // Try the system-wide lookup first, then ask the window's own app (more reliable for some apps).
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
                                            Float(point.x), Float(point.y), &el) == .success,
           let e = el, isGreen(e) { found = e }
        if found == nil, let pid = topWindowPID(at: point) {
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

// MARK: - Menu rows that stay open when clicked

/// A menu row drawn by hand. Because it is a custom view with no action, clicking it does not
/// dismiss the menu, so several options can be toggled in a row.
final class ToggleRowView: NSView {
    private let title: () -> String
    private let isOn: () -> Bool
    private let showsCheck: Bool
    private let onToggle: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }

    static let font = NSFont.menuFont(ofSize: 0)

    static func width(for text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + 54
    }

    init(minWidth: CGFloat, showsCheck: Bool, title: @escaping () -> String,
         isOn: @escaping () -> Bool, onToggle: @escaping () -> Void) {
        self.title = title; self.isOn = isOn; self.showsCheck = showsCheck; self.onToggle = onToggle
        super.init(frame: NSRect(x: 0, y: 0, width: minWidth, height: 22))
        autoresizingMask = [.width]
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        if hovering {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        let color: NSColor = hovering ? .selectedMenuItemTextColor : .labelColor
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
        onToggle()
        needsDisplay = true
    }
}

// MARK: - App delegate / menu bar UI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let monitor = DockMonitor()
    private let greenHandler = GreenButtonHandler()
    private var statusItem: NSStatusItem!
    private var signalSources: [DispatchSourceSignal] = []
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
        greenHandler.onMaximise = { [weak self] win in self?.monitor.toggleMaximise(win) }
        greenHandler.wantsActive = monitor.greenButtonMaximise

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.monitor.restoreOriginal(); exit(0) }
            src.resume()
            signalSources.append(src)
        }
    }

    func applicationWillTerminate(_ notification: Notification) { monitor.restoreOriginal() }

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
                       isOn: @escaping () -> Bool, action: @escaping () -> Void) {
            let item = NSMenuItem()
            item.view = ToggleRowView(minWidth: widest, showsCheck: check, title: title, isOn: isOn, onToggle: action)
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
        add("Quit DockDipper", #selector(quit), key: "q")
    }

    @objc private func toggleEnabled() { monitor.enabled.toggle() }
    @objc private func toggleMaxHides() { monitor.maximiseHidesDock.toggle() }
    @objc private func toggleGreen() {
        monitor.greenButtonMaximise.toggle()
        greenHandler.wantsActive = monitor.greenButtonMaximise
        if monitor.greenButtonMaximise && !AXIsProcessTrusted() { requestAccessibility() }
    }
    @objc private func setSensitivity(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? CGFloat { monitor.margin = v }
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("Launch at login failed: \(error)") }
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
