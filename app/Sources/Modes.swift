import AppKit
import ApplicationServices

// Hunter's AeroSpace modes, carried over: reading mode, the recording stage, and the prompter.
// Window frames here use Accessibility coordinates (origin at the top left of the main screen).

enum Screens {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// True when the Mac's own screen is the only one connected.
    static func laptopOnly() -> Bool {
        let screens = NSScreen.screens
        return !screens.isEmpty && screens.allSatisfy { s in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(id) != 0
        }
    }

    static func axFrame(_ cocoa: CGRect) -> CGRect {
        CGRect(x: cocoa.minX, y: primaryHeight - cocoa.maxY, width: cocoa.width, height: cocoa.height)
    }

    /// The screen holding most of a window (Accessibility coordinates), else the main screen.
    static func screen(for axRect: CGRect) -> NSScreen? {
        let center = CGPoint(x: axRect.midX, y: axRect.midY)
        return NSScreen.screens.first { axFrame($0.frame).contains(center) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    static func menuBarInset(_ s: NSScreen) -> CGFloat { max(0, s.frame.maxY - s.visibleFrame.maxY) }

    /// The display's UUID, which OmniWM matches per-screen settings by.
    static func uuid(_ s: NSScreen) -> String? {
        guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, u) as String
    }

    /// Where tiled windows can go on a screen with no gaps: below the menu bar and OmniWM's workspace bar.
    static func usableFrame(_ s: NSScreen) -> CGRect {
        var r = axFrame(s.visibleFrame)
        let bar = omniReservedTop(s)
        r.origin.y += bar
        r.size.height -= bar
        return r
    }

    /// Height OmniWM's workspace bar keeps free at the top of a screen (0 when it sits inside the menu bar).
    static func omniReservedTop(_ s: NSScreen) -> CGFloat {
        let r = Dispatchers.omniwmctl(["query", "displays", "--fields", "frame,reserved-insets", "--format", "json"], quiet: true)
        guard r.ok, let data = r.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return 0 }
        var found: CGFloat?
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                if let f = d["frame"] as? [String: Any], let insets = d["reservedInsets"] as? [String: Any],
                   let x = f["x"] as? Double, let y = f["y"] as? Double, abs(x - s.frame.minX) < 1, abs(y - s.frame.minY) < 1 {
                    found = CGFloat(insets["top"] as? Double ?? 0)
                }
                d.values.forEach(walk)
            } else if let a = v as? [Any] { a.forEach(walk) }
        }
        walk(json)
        return found ?? 0
    }
}

@_silgen_name("_AXUIElementGetWindow") private func axWindowNumber(_ element: AXUIElement, _ number: UnsafeMutablePointer<CGWindowID>) -> AXError

/// The focused window as OmniWM sees it, plus its Accessibility handle for moving and sizing it.
struct FocusedWindow {
    let id: String
    let pid: pid_t
    let floating: Bool
    /// The window's CoreGraphics number (OmniWM's `window-id`), for a window that may not be its app's focused one.
    var windowNumber: CGWindowID? = nil

    static func current() -> FocusedWindow? {
        let r = Dispatchers.omniwmctl(["query", "windows", "--focused", "--fields", "id,pid,mode", "--format", "json"])
        guard r.ok, let data = r.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var result: FocusedWindow?
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                if let id = d["id"] as? String, id.hasPrefix("ow_"), let pid = d["pid"] as? Int {
                    result = FocusedWindow(id: id, pid: pid_t(pid), floating: (d["mode"] as? String) == "floating")
                }
                d.values.forEach(walk)
            } else if let a = v as? [Any] { a.forEach(walk) }
        }
        walk(json)
        return result
    }

    var element: AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        if let windowNumber {
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
                  let windows = ref as? [AXUIElement] else { return nil }
            return windows.first { var n: CGWindowID = 0; return axWindowNumber($0, &n) == .success && n == windowNumber }
        }
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    var frame: CGRect? {
        guard let w = element else { return nil }
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success,
              let p, let s else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    /// Float the window (if tiled) and place it. OmniWM animates a newly floated window, so wait for that
    /// to settle, then set the frame and set it again if the window drifted.
    func floatAndPlace(_ target: (NSScreen) -> CGRect?) -> Bool {
        if !floating {
            Dispatchers.omniwmctl(["window", "toggle-floating", id])
            usleep(350_000)
        }
        guard let screen = Screens.screen(for: frame ?? .zero), let rect = target(screen) else { return false }
        for _ in 0..<3 {
            guard let w = element else { return false }
            var origin = rect.origin, size = rect.size
            if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
            if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
            if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
            usleep(250_000)
            if let now = frame, abs(now.minX - rect.minX) < 2, abs(now.minY - rect.minY) < 2 { break }
        }
        return true
    }
}

enum Modes {
    static func size(_ arg: String, default d: CGSize) -> CGSize {
        let n = arg.lowercased().split(whereSeparator: { $0 == "x" || $0 == " " || $0 == "," }).compactMap { Double($0) }
        return n.count >= 2 ? CGSize(width: n[0], height: n[1]) : d
    }

    /// The recording stage: a box of `stage` size centered where tiled windows go on the screen.
    /// A stage too big for the screen shrinks to the largest box of the same shape inside the normal
    /// 10-point gaps, so record mode works at any display setting (2134×1200 fills the ultrawide at
    /// "looks like 3200×1350"; at 2560×1080 it doesn't fit).
    static func stageRect(_ stage: CGSize, on screen: NSScreen) -> CGRect? {
        let u = Screens.usableFrame(screen)
        guard stage.width > 0, stage.height > 0 else { return nil }
        var size = stage
        if stage.width > u.width || stage.height > u.height {
            let scale = min((u.width - 20) / stage.width, (u.height - 20) / stage.height)
            guard scale > 0 else { return nil }
            size = CGSize(width: (stage.width * scale).rounded(.down), height: (stage.height * scale).rounded(.down))
        }
        return CGRect(x: u.minX + ((u.width - size.width) / 2).rounded(.down),
                      y: u.minY + ((u.height - size.height) / 2).rounded(.down),
                      width: size.width, height: size.height)
    }

    // MARK: reading mode (⌥⇧F)

    /// Float the window as a centered reading column; press again to put it back in the tiling and out of reading mode.
    static func readingMode(_ arg: String) {
        guard let w = FocusedWindow.current() else { return }
        if w.floating {
            if Dispatchers.omniwmctl(["window", "toggle-floating", w.id]).ok { ReadingWindows.forget(w.id) }
            return
        }
        let maxWidth = Double(arg.trimmingCharacters(in: .whitespaces)) ?? ReadingWindows.defaultWidth
        // Floated even when it can't be placed, so it is a reading-mode window either way.
        defer { ReadingWindows.add(w.id, maxWidth: maxWidth) }
        _ = w.floatAndPlace { readingRect(on: $0, maxWidth: maxWidth) }
    }

    /// The reading column: 68% of the usable width (at most `maxWidth`) by 85% of its height, centered.
    static func readingRect(on screen: NSScreen, maxWidth: Double) -> CGRect {
        let u = Screens.usableFrame(screen)
        let width = min(u.width * 0.68, CGFloat(maxWidth)).rounded()
        let height = (u.height * 0.85).rounded()
        return CGRect(x: u.minX + ((u.width - width) / 2).rounded(), y: u.minY + ((u.height - height) / 2).rounded(),
                      width: width, height: height)
    }

    // MARK: reserved room at a screen edge (`reserve, right 336 <display UUID>`)

    /// Room an app's own panel keeps at a screen's edge, like Hyprland's `addreserved`; tiled windows stay out
    /// of it. One line per display: "<display UUID> <top> <right> <bottom> <left>".
    static var reserveState: String { Paths.stateDir + "/reserved" }

    static func reserved() -> [String: (top: Double, right: Double, bottom: Double, left: Double)] {
        guard let s = try? String(contentsOfFile: reserveState, encoding: .utf8) else { return [:] }
        var out: [String: (top: Double, right: Double, bottom: Double, left: Double)] = [:]
        for line in s.split(separator: "\n") {
            let f = line.split(whereSeparator: \.isWhitespace)
            let n = f.dropFirst().compactMap { Double($0) }
            if f.count == 5, n.count == 4 { out[String(f[0]).uppercased()] = (n[0], n[1], n[2], n[3]) }
        }
        return out
    }

    /// `side points [display UUID]`: keep `points` free at that edge of the display (the focused window's screen
    /// when no UUID is given); 0 frees it again. Recorder overlays call this as they show and hide.
    static func reserve(_ arg: String, config: () -> HyprConfig) {
        let f = arg.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        let sides = ["top", "right", "bottom", "left"]
        guard f.count >= 2, let side = sides.firstIndex(of: f[0].lowercased()), let points = Double(f[1]), points >= 0 else {
            Dispatchers.notify?("reserve: use `reserve, right 336` or `reserve, right 0`")
            return
        }
        let frame = FocusedWindow.current()?.frame
        let screen = frame.flatMap({ Screens.screen(for: $0) }) ?? NSScreen.main
        guard let uuid = (f.count >= 3 ? f[2] : screen.flatMap(Screens.uuid))?.uppercased() else { return }
        // Two `reserve` runs (one per display or edge) would both read the file and the last write would drop the
        // other's room, so read, update and settings write happen under one lock.
        let lock = open(reserveState + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard lock >= 0 else { Dispatchers.notify?("reserve: can't open \(reserveState).lock"); return }
        defer { close(lock) }
        var locked: Int32
        repeat { locked = flock(lock, LOCK_EX) } while locked != 0 && errno == EINTR
        guard locked == 0 else { Dispatchers.notify?("reserve: can't lock \(reserveState).lock"); return }
        var all = reserved()
        var r = all[uuid] ?? (0, 0, 0, 0)
        switch side {
        case 0: r.top = points
        case 1: r.right = points
        case 2: r.bottom = points
        default: r.left = points
        }
        all[uuid] = r
        let lines = all.filter { $0.value != (0, 0, 0, 0) }.sorted { $0.key < $1.key }
            .map { k, v in ([k] + [v.top, v.right, v.bottom, v.left].map { String(format: "%.0f", $0) }).joined(separator: " ") }
        if lines.isEmpty { try? FileManager.default.removeItem(atPath: reserveState) }
        else { try? (lines.joined(separator: "\n") + "\n").write(toFile: reserveState, atomically: true, encoding: .utf8) }
        OmniSettings.apply(config())
    }

    // MARK: record mode (Hyper+R)

    /// OmniWM gap values for the stage, saved while record mode is on: outer top, right, bottom, left.
    static var recordState: String { Paths.stateDir + "/record-mode" }

    static func recordGaps() -> (top: Double, right: Double, bottom: Double, left: Double)? {
        guard let s = try? String(contentsOfFile: recordState, encoding: .utf8) else { return nil }
        let n = s.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        return n.count == 4 ? (n[0], n[1], n[2], n[3]) : nil
    }

    static func recordMode(_ arg: String, config: () -> HyprConfig) {
        if FileManager.default.fileExists(atPath: recordState) {
            try? FileManager.default.removeItem(atPath: recordState)
            OmniSettings.apply(config())
            Dispatchers.notify?("Record mode off")
            return
        }
        let stage = size(arg, default: CGSize(width: 2134, height: 1200))
        let frame = FocusedWindow.current()?.frame
        guard let screen = frame.flatMap({ Screens.screen(for: $0) }) ?? NSScreen.main,
              let rect = stageRect(stage, on: screen) else {
            Dispatchers.notify?("Record mode: a \(Int(stage.width))×\(Int(stage.height)) stage doesn't fit this screen")
            return
        }
        // OmniWM measures the top gap from the screen's top edge, menu bar included.
        let v = Screens.axFrame(screen.visibleFrame)
        let bar = Screens.omniReservedTop(screen)
        let top = Screens.menuBarInset(screen) + (rect.minY - v.minY - bar)
        let gaps = [top, v.maxX - rect.maxX, v.maxY - rect.maxY, rect.minX - v.minX].map { String(format: "%.0f", $0) }
        try? gaps.joined(separator: " ").write(toFile: recordState, atomically: true, encoding: .utf8)
        OmniSettings.apply(config())
        let shrunk = rect.size != stage ? " (\(Int(stage.width))×\(Int(stage.height)) is too big for this screen)" : ""
        Dispatchers.notify?("Record mode on: \(Int(rect.width))×\(Int(rect.height)) stage\(shrunk)")
    }

    // MARK: prompter (Hyper+P)

    static var prompterState: String { Paths.stateDir + "/prompter-window" }

    /// Float the focused window (your Obsidian note) into the margin right of the recording stage;
    /// press again to put that window back in the tiling.
    static func prompter(_ arg: String) {
        if let id = (try? String(contentsOfFile: prompterState, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) {
            try? FileManager.default.removeItem(atPath: prompterState)
            if !id.isEmpty { Dispatchers.omniwmctl(["window", "toggle-floating", id]) }
            Dispatchers.notify?("Prompter off")
            return
        }
        guard let w = FocusedWindow.current() else { return }
        let stage = size(arg, default: CGSize(width: 2134, height: 1200))
        var roomy = true
        let placed = w.floatAndPlace { screen in
            guard let st = stageRect(stage, on: screen) else { roomy = false; return nil }
            let v = Screens.axFrame(screen.visibleFrame)
            let x = st.maxX + 8, width = v.maxX - 8 - x
            guard width >= 200 else { roomy = false; return nil }
            return CGRect(x: x, y: st.minY, width: width, height: st.height)
        }
        guard placed else {
            if !w.floating { Dispatchers.omniwmctl(["window", "toggle-floating", w.id]) }
            Dispatchers.notify?(roomy ? "Prompter: no window to move" : "Prompter: no room right of the stage on this screen")
            return
        }
        try? w.id.write(toFile: prompterState, atomically: true, encoding: .utf8)
        Dispatchers.notify?("Prompter on")
    }
}

/// The windows in reading mode. A window stays in reading mode until ⌥⇧F tiles it, `togglefloating` flips it, it
/// closes or it goes to a scratchpad. While it shares a workspace with another window it is tiled; alone again, it
/// floats back to the reading column. Only workspace moves change that, and only on the two workspaces a move
/// touched. Windows floated any other way (rules, dialogs, the prompter) are never listed and never touched.
enum ReadingWindows {
    /// One window id per line, followed by the reading column's max width when one was given.
    static var stateFile: String { Paths.stateDir + "/reading-mode" }
    /// Reading-mode windows left alone on a hidden workspace, to float back once it shows: OmniWM floats a hidden
    /// window, but it puts back its own frame when the workspace shows, so the column can't be placed before.
    static func pendingFile(_ path: String) -> String { path + "-restore" }
    static let defaultWidth = 1600.0

    /// One window as `omniwmctl query windows` reports it; `workspace` is the workspace's id. `hidden`: on a workspace
    /// not on screen (or its app is hidden). `pid` and `windowNumber` find its Accessibility handle.
    struct Live: Equatable {
        var id: String
        var workspace: String
        var floating: Bool
        var scratchpad = false
        var focused = false
        var hidden = false
        var pid: Int32 = 0
        var windowNumber: UInt32 = 0
    }

    typealias Omni = ([String]) -> Dispatchers.Result
    /// Floats are placed as the reading column through Accessibility; tests swap this out.
    typealias Place = (Live) -> Void
    static let omniwmctl: Omni = { Dispatchers.omniwmctl($0) }
    /// Placed, then checked again a moment later: when the move switched workspaces, OmniWM puts back the frame it
    /// floated the window at once its switch animation ends, which can be after the first placement.
    static let placeColumn: Place = { w in
        let win = FocusedWindow(id: w.id, pid: w.pid, floating: true, windowNumber: w.windowNumber)
        for _ in 0..<3 {
            var target: CGRect?
            _ = win.floatAndPlace { screen in target = Modes.readingRect(on: screen, maxWidth: width(w.id)); return target }
            usleep(400_000)
            guard let target, let now = win.frame else { return }
            if abs(now.minX - target.minX) < 2, abs(now.minY - target.minY) < 2, abs(now.width - target.width) < 2 { return }
        }
    }

    /// Window id -> max width given ("" for none).
    private static func entries(_ path: String) -> [String: String] {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for line in s.split(separator: "\n") {
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            if let id = f.first, id.hasPrefix("ow_") { out[id] = f.count > 1 ? f[1] : "" }
        }
        return out
    }

    static func load(_ path: String = stateFile) -> Set<String> { Set(entries(path).keys) }

    static func width(_ id: String, _ path: String = stateFile) -> Double { entries(path)[id].flatMap(Double.init) ?? defaultWidth }

    private static func write(_ all: [String: String], _ path: String) {
        if all.isEmpty { try? FileManager.default.removeItem(atPath: path); return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let lines = all.keys.sorted().map { all[$0]!.isEmpty ? $0 : "\($0) \(all[$0]!)" }
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Keep `ids`, with the widths they had.
    static func save(_ ids: Set<String>, _ path: String = stateFile) {
        let old = entries(path)
        write(Dictionary(uniqueKeysWithValues: ids.map { ($0, old[$0] ?? "") }), path)
    }

    static func add(_ id: String, maxWidth: Double? = nil, _ path: String = stateFile) {
        var all = entries(path)
        let w = maxWidth.map { String(format: "%g", $0) } ?? ""
        guard all[id] != w else { return }
        all[id] = w
        write(all, path)
    }

    static func remove(_ id: String, _ path: String = stateFile) {
        var ids = load(path)
        if ids.remove(id) != nil { save(ids, path) }
    }

    /// Out of reading mode for good.
    static func forget(_ id: String, _ path: String = stateFile) {
        remove(id, path)
        remove(id, pendingFile(path))
    }

    /// The listed windows still in reading mode: open and not sent to a scratchpad (OmniWM keeps a scratchpad window
    /// floating on its old workspace; tiling it would pull it out of the scratchpad). A listed window may be tiled: it
    /// shares its workspace.
    static func prune(_ ids: Set<String>, live: [Live]) -> Set<String> {
        ids.intersection(live.filter { !$0.scratchpad }.map(\.id))
    }

    /// The windows on `workspace` that make it shared: tiled ones and reading-mode ones. Dialogs and other floating
    /// windows don't count.
    static func occupants(_ workspace: String, tracked: Set<String>, live: [Live]) -> [Live] {
        live.filter { $0.workspace == workspace && !$0.scratchpad && (!$0.floating || tracked.contains($0.id)) }
    }

    /// On each of `workspaces`: reading-mode windows that float with company are to tile; a tiled one alone is to
    /// float back.
    static func plan(_ tracked: Set<String>, live: [Live], workspaces: [String]) -> (tile: [Live], restore: [Live]) {
        var tile: [Live] = [], restore: [Live] = []
        for ws in Set(workspaces).sorted() {
            let here = occupants(ws, tracked: tracked, live: live)
            let mine = here.filter { tracked.contains($0.id) }
            if here.count > 1 { tile += mine.filter(\.floating) }
            else if let w = mine.first, !w.floating { restore.append(w) }
        }
        return (tile, restore)
    }

    /// Windows from `omniwmctl query windows` (all of them, or those `selector` picks); nil when OmniWM didn't answer.
    static func read(_ omni: Omni, _ selector: [String] = []) -> [Live]? {
        let r = omni(["query", "windows"] + selector
                     + ["--fields", "id,pid,window-id,workspace,mode,is-focused,is-scratchpad,hidden-reason", "--format", "json"])
        guard r.ok, let data = r.output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = (root["result"] as? [String: Any])?["payload"] as? [String: Any],
              let list = payload["windows"] as? [[String: Any]] else { return nil }
        return list.compactMap { w in
            guard let id = w["id"] as? String, let ws = (w["workspace"] as? [String: Any])?["id"] as? String else { return nil }
            return Live(id: id, workspace: ws, floating: w["mode"] as? String == "floating",
                        scratchpad: w["isScratchpad"] as? Bool ?? false, focused: w["isFocused"] as? Bool ?? false,
                        hidden: w["hiddenReason"] is String, pid: Int32(w["pid"] as? Int ?? 0),
                        windowNumber: UInt32(w["windowId"] as? Int ?? 0))
        }
    }

    /// Float `windows` and place them as the reading column; the ids that floated.
    static func restore(_ windows: [Live], omni: Omni, pause: (useconds_t) -> Void, place: Place) -> [String] {
        let floated = windows.filter { omni(["window", "toggle-floating", $0.id]).ok }
        guard !floated.isEmpty else { return [] }
        pause(350_000) // OmniWM animates a newly floated window; place it once that settles
        floated.forEach(place)
        return floated.map(\.id)
    }

    /// Run `move` (a workspace move of the focused window), then fix the reading-mode windows on the two workspaces it
    /// touched: tile those that now have company, float back those now alone (on the workspace the move ends on now,
    /// elsewhere once their workspace shows: `restorePending`). Focus ends where the move means it to: on the moved
    /// window when it `follow`s, on the source workspace when it is silent. OmniWM hands focus on a moment after a move
    /// and a newly tiled or floated window can take it, so when anything changed, focus is checked until it rests there
    /// and steered back.
    static func afterMove(follow: Bool, omni: Omni = omniwmctl, path: String = stateFile,
                          pause: (useconds_t) -> Void = { usleep($0) }, place: Place = placeColumn, _ move: () -> Void) {
        let ids = load(path)
        // No reading-mode window (the usual case): no extra queries.
        guard !ids.isEmpty, let before = read(omni, ["--focused"])?.first else { return move() }
        move()
        guard let live = read(omni) else { return }
        let tracked = prune(ids, live: live)
        if tracked != ids { save(tracked, path) }
        guard let destination = live.first(where: { $0.id == before.id })?.workspace, destination != before.workspace else { return }
        let (tile, back) = plan(tracked, live: live, workspaces: [before.workspace, destination])
        let tiled = tile.filter { omni(["window", "toggle-floating", $0.id]).ok }.map(\.id)
        // Float back at once only on the workspace the move ends on, whatever OmniWM reports: right after a move it can
        // still report the workspace it is showing as hidden and the one it is hiding as shown, and a window floated
        // while hidden gets OmniWM's frame back when it shows.
        let shown = follow ? destination : before.workspace
        let now = back.filter { $0.workspace == shown }
        let restored = restore(now, omni: omni, pause: pause, place: place)
        // Windows waiting to float back: those this move left alone on a hidden workspace replace any on the two
        // workspaces it touched.
        let touched = Set(live.filter { $0.workspace == before.workspace || $0.workspace == destination }.map(\.id))
        withPendingLock(path) {
            let pending = load(pendingFile(path))
            let wait = pending.intersection(tracked).subtracting(touched).union(back.map(\.id)).subtracting(restored)
            if wait != pending { save(wait, pendingFile(path)) }
        }
        if !tiled.isEmpty { Log.write("reading mode: tiled \(tiled.joined(separator: " ")) after a move") }
        if !restored.isEmpty { Log.write("reading mode: floated back \(restored.joined(separator: " ")) after a move") }
        guard !tiled.isEmpty || !restored.isEmpty else { return }
        if follow {
            settle({ $0?.id == before.id }, target: before.id, omni: omni, pause: pause)
        } else if let stay = live.first(where: { $0.focused && $0.workspace == before.workspace })
                    ?? live.first(where: { $0.workspace == before.workspace && $0.id != before.id && !$0.scratchpad }) {
            settle({ $0?.workspace == before.workspace }, target: stay.id, omni: omni, pause: pause)
        }
    }

    static func hasPending(_ path: String = stateFile) -> Bool { FileManager.default.fileExists(atPath: pendingFile(path)) }

    /// The agent's tick and a `hyprctl dispatch` run in separate processes; without the lock both could float the
    /// same window back, and the second toggle would tile it again.
    static func withPendingLock<T>(_ path: String, _ body: () -> T) -> T {
        let fd = open(pendingFile(path) + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 && errno == EINTR {}
        return body()
    }

    /// Float back the reading-mode windows a move left alone on a hidden workspace, once it shows. Run after
    /// `workspace` and on the agent's 1 s tick (for other ways a workspace shows: the bar, Cmd-Tab). A window that has
    /// company again, was tiled or floated since, or is no longer in reading mode is dropped.
    static func restorePending(omni: Omni = omniwmctl, path: String = stateFile, pause: (useconds_t) -> Void = { usleep($0) },
                               place: Place = placeColumn) {
        guard hasPending(path) else { return }
        withPendingLock(path) {
            let pending = load(pendingFile(path))
            guard !pending.isEmpty, let live = read(omni) else { return }
            let tracked = prune(load(path), live: live)
            var wait = Set<String>(), due: [Live] = []
            for id in pending {
                guard tracked.contains(id), let w = live.first(where: { $0.id == id }), !w.floating,
                      occupants(w.workspace, tracked: tracked, live: live).count == 1 else { continue }
                if w.hidden { wait.insert(id) } else { due.append(w) }
            }
            // Shown in two reads a moment apart: OmniWM can report a workspace it is hiding as shown for a moment.
            if !due.isEmpty {
                pause(200_000)
                let still = Set((read(omni) ?? []).filter { !$0.hidden && !$0.floating }.map(\.id))
                wait.formUnion(due.map(\.id).filter { !still.contains($0) })
                due = due.filter { still.contains($0.id) }
            }
            let restored = restore(due, omni: omni, pause: pause, place: place)
            if wait != pending { save(wait, pendingFile(path)) }
            if !restored.isEmpty { Log.write("reading mode: floated back \(restored.joined(separator: " ")) as its workspace showed") }
        }
    }

    /// Wait until two focus reads in a row satisfy `ok`, navigating to `target` after each that doesn't. Gives up
    /// after about a second.
    static func settle(_ ok: (Live?) -> Bool, target: String, omni: Omni, pause: (useconds_t) -> Void) {
        var good = 0
        for _ in 0..<10 {
            if ok(read(omni, ["--focused"])?.first) {
                good += 1
                if good == 2 { return }
            } else {
                good = 0
                _ = omni(["window", "navigate", target])
            }
            pause(100_000)
        }
    }

    /// `togglefloating` on the focused window: it leaves reading mode.
    static func forgetFocused(omni: Omni = omniwmctl, path: String = stateFile) {
        let ids = load(path)
        guard !ids.isEmpty, let id = read(omni, ["--focused"])?.first?.id, ids.contains(id) else { return }
        forget(id, path)
    }
}
