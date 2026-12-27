import AppKit

/// Window moves drawn with pictures (`pictures = true` in `animations { }`; needs Screen Recording).
///
/// OmniWM animates a move by resizing the real windows through Accessibility at every step, and an app that is slow to
/// follow skips steps. Here the windows are first covered with pictures of themselves. Core Animation glides those at the
/// screen's full rate while OmniWM moves the real windows underneath, and once they are in place the pictures go.
///
/// Every frame here is global with a top-left origin, as CGWindowList reports it.
enum Glide {
    typealias Frames = [CGWindowID: CGRect]

    // MARK: switches (main thread sets them)

    /// The config asks for pictures. Only the daemon sets it: the CLI has no run loop to draw with.
    private(set) static var wanted = false
    private static var permitted = false
    private static var speed = 1.0

    static var ready: Bool { wanted && permitted }

    static func configure(_ config: HyprConfig) {
        wanted = config.bool("animations:pictures") == true && config.bool("animations:enabled") != false
        speed = min(4, max(0.25, config.double("animations:speed") ?? 1))
        guard wanted, !permitted else { return }
        permitted = CGPreflightScreenCaptureAccess()
        if permitted { return Log.write("pictures: on") }
        guard waited == nil else { return }
        waited = 0
        Log.write("pictures: waiting for Screen Recording permission; windows move the plain way until then")
        CGRequestScreenCaptureAccess()
    }

    /// Seconds since the permission was asked for.
    private static var waited: Int?

    /// On the daemon's one-second tick. macOS keeps answering "no" to a process that started before the switch was turned
    /// on, so for ten minutes ask with a fresh one now and then, and once that gets a "yes" let launchd restart the agent.
    static func checkPermission() {
        guard wanted, !permitted, let seconds = waited, seconds < 600 else { return }
        waited = seconds + 1
        guard waited! % 5 == 0 else { return }
        let fresh = Process()
        fresh.executableURL = Bundle.main.executableURL
        fresh.arguments = ["may-record"]
        fresh.terminationHandler = { p in
            guard p.terminationStatus == 0 else { return }
            Log.write("restarting to pick up Screen Recording permission")
            kill(getpid(), SIGTERM)
        }
        try? fresh.run()
    }

    // MARK: one move (on Dispatchers.omniQueue)

    /// How long the glide takes, and how long the pictures take to clear after it.
    private static var length: Double { 0.27 / speed }
    private static let clearing = 0.06
    /// How long a window's new look takes to blend in.
    fileprivate static let blending = 0.08

    /// Cover the windows, `change` the layout, and glide the pictures to the slots it returns; nil if it failed or
    /// OmniWM doesn't say. Where pictures can't be used, `plain` runs instead and OmniWM's own animation shows.
    static func run(_ slots: Frames, plain: () -> Void, change: () -> Frames?) {
        guard ready, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let fit = cover(slots) else {
            uncover()
            return plain()
        }
        guard let now = change() else { return uncover() }
        let gliding = DispatchQueue.main.sync { () -> (targets: Frames, turn: Int)? in
            guard let stage else { return nil }
            let targets = fit.frames(now, minimums: minimums)
            return (targets, stage.glide(to: targets, speed: speed))
        }
        guard let gliding else { return }
        queue.async { watch(gliding.targets, slots: now, fit: fit, turn: gliding.turn) }
    }

    /// The windows and dialogs on screen, other than HyprMac's own.
    static func windowsOnScreen() -> Set<CGWindowID> {
        Set(Window.onScreen().filter { (0..<20).contains($0.layer) }.map(\.id))
    }

    /// Take the pictures away now, for anything that shows other windows (a workspace switch, say).
    static func uncover() {
        guard wanted else { return }
        DispatchQueue.main.async { stage?.remove(); stage = nil }
    }

    private static let queue = DispatchQueue(label: "hyprmac.glide", qos: .userInteractive)
    /// Main thread only.
    private static var stage: Stage?
    /// Windows that refused to be as small as their slot, and the size they kept. OmniWM knows these but doesn't say.
    /// Main thread only.
    private static var minimums: [CGWindowID: CGSize] = [:]
    /// The last layout that was measured, per display: windows still moving can't be measured.
    private static var fits: [CGDirectDisplayID: TileFit] = [:]

    /// Put pictures over the windows, or keep the ones a move a moment ago left there. nil: the plain way it is.
    private static func cover(_ slots: Frames) -> TileFit? {
        let kept = DispatchQueue.main.sync { () -> TileFit? in
            guard let stage, slots.keys.allSatisfy({ stage.items[$0] != nil }) else { return nil }
            stage.hold()
            return stage.fit
        }
        if let kept { return kept }
        let windows = Window.onScreen()
        let tiles = windows.filter { slots[$0.id] != nil }
        guard tiles.count == slots.count, let middle = tiles.first.map({ CGPoint(x: $0.frame.midX, y: $0.frame.midY) }) else { return nil }
        var display = CGDirectDisplayID(), count: UInt32 = 0
        guard CGGetDisplaysWithPoint(middle, 1, &display, &count) == .success, count == 1 else { return nil }
        let screen = CGDisplayBounds(display)
        let real = Dictionary(uniqueKeysWithValues: tiles.map { ($0.id, $0.frame) })
        let exact = TileFit(slots: slots, real: real)
        if let exact { fits[display] = exact }
        guard let fit = exact ?? fits[display] ?? TileFit(roughly: slots, real: real) else { return nil }
        // Windows of other workspaces are parked with a pixel or two showing.
        let seen = windows.filter { w in let part = w.frame.intersection(screen); return part.width > 4 && part.height > 4 }
        let shown = seen.filter { $0.layer == 0 }
        // A window that may not be captured would turn blank.
        guard shown.count <= 12, shown.allSatisfy(\.capturable) else { return nil }
        let below = seen.filter { $0.layer < 0 && $0.owner != "Window Server" }.map(\.id)
        let pictures = Capture.each(shown.map(\.id))
        guard tiles.allSatisfy({ pictures[$0.id] != nil }), let backdrop = Desktop.picture(of: below, on: display) else { return nil }
        return DispatchQueue.main.sync {
            stage?.remove()
            stage = Stage(display: display, screen: screen, fit: fit, backdrop: backdrop, tiles: Set(slots.keys),
                          windows: shown.reversed().compactMap { w in pictures[w.id].map { (w, $0) } })
            return stage?.fit
        }
    }

    /// Terminals keep to whole characters, so a few points off the slot say nothing about a window's minimum.
    private static let tolerance: CGFloat = 24

    /// The minimum of a window with this side, in a slot with that one.
    private static func minimum(_ side: CGFloat, _ slot: CGFloat, _ known: CGFloat) -> CGFloat {
        side > slot + tolerance ? side : side < known - tolerance ? 0 : known
    }

    /// Follow the real windows: give the pictures of resized ones their new look, and clear the pictures once everything
    /// is in place. A newer move takes over by giving the stage a new turn.
    private static func watch(_ aim: Frames, slots: Frames, fit: TileFit, turn: Int) {
        var targets = aim
        let ids = Array(targets.keys)
        var pictured = DispatchQueue.main.sync { stage?.turn == turn ? stage?.items.mapValues(\.pictured) : nil } ?? [:]
        let start = DispatchTime.now().uptimeNanoseconds
        var end = length, still = 0
        var last: Frames = [:]
        while true {
            usleep(8_000)
            guard let age = DispatchQueue.main.sync(execute: { stage?.turn == turn ? stage?.age : nil }) else { return }
            let now = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let real = Window.frames(of: ids)
            still = real == last ? still + 1 : 0
            last = real
            let there = ids.allSatisfy { id in real[id].map { $0.isNear(targets[id]!) } ?? true }
            let close = there || ids.allSatisfy { id in real[id].map { $0.isNear(targets[id]!, within: tolerance) } ?? true }
            let resized = real.filter { id, frame in
                pictured[id].map { abs($0.width - frame.width) > 1 || abs($0.height - frame.height) > 1 } ?? false
            }
            // A picture taken while the app still follows a resize can catch it half drawn, so wait for the end of it; only
            // a held resize key goes on long enough to need one before that.
            if now > 1.5 {
                break   // An app that never gets there.
            } else if !resized.isEmpty, (there && still > 0) || age > 0.25 {
                let pictures = Capture.each(Array(resized.keys))
                let sizes = DispatchQueue.main.sync { () -> [CGWindowID: CGSize]? in
                    guard let stage, stage.turn == turn else { return nil }
                    for (id, picture) in pictures { stage.renew(id, picture) }
                    return stage.items.mapValues(\.pictured)
                }
                guard let sizes else { return }
                pictured = sizes
                end = max(end, now + blending)
            } else if there, now >= end {
                break
            } else if !there, still >= (close ? 3 : 8), close || now > 0.2 {
                // A window keeps to its own sizes: glide on to where they all really are.
                targets.merge(real) { $1 }
                DispatchQueue.main.async {
                    for (id, frame) in real {
                        let slot = fit.frame(slots[id]!)
                        let known = minimums[id] ?? .zero
                        let least = CGSize(width: minimum(frame.width, slot.width, known.width), height: minimum(frame.height, slot.height, known.height))
                        minimums[id] = least == .zero ? nil : least
                    }
                    guard let stage, stage.turn == turn else { return }
                    _ = stage.glide(to: targets, speed: speed, keepingTurn: true)
                }
                end = now + length / 2
            }
        }
        DispatchQueue.main.async {
            guard let stage, stage.turn == turn else { return }
            stage.fade(clearing)
            DispatchQueue.main.asyncAfter(deadline: .now() + clearing + 0.01) {
                guard Glide.stage === stage, stage.turn == turn else { return }
                stage.remove()
                Glide.stage = nil
                queue.async { Desktop.renew() }
            }
        }
    }
}

/// How OmniWM's Dwindle slots map to the screen, measured from windows at rest: the area they fill and the gap between
/// them. OmniWM's own sum (bar, gaps, border, notch) changes with its releases.
struct TileFit: Equatable {
    var area: CGRect
    var gap: CGFloat

    /// `slots` are parts of a 1 by 1 square, y pointing down. nil when the windows aren't where the slots say, because
    /// they are still moving or one has a minimum size.
    init?(slots: Glide.Frames, real: Glide.Frames) {
        guard let first = real.values.first, slots.keys.allSatisfy({ real[$0] != nil }) else { return nil }
        area = real.values.reduce(first) { $0.union($1) }
        gap = 0
        for (id, slot) in slots {
            let inner = (slot.minX > 0.001 ? 1 : 0) + (slot.maxX < 0.999 ? 1 : 0)
            if inner > 0 {
                gap = max(0, 2 * (slot.width * area.width - real[id]!.width) / CGFloat(inner))
                break
            }
            let innerY = (slot.minY > 0.001 ? 1 : 0) + (slot.maxY < 0.999 ? 1 : 0)
            if innerY > 0 {
                gap = max(0, 2 * (slot.height * area.height - real[id]!.height) / CGFloat(innerY))
                break
            }
        }
        for (id, slot) in slots where !frame(slot).isNear(real[id]!) { return nil }
    }

    /// Good enough to start with where a window that keeps to its own sizes spoils the exact measure. A miss of a few
    /// points is made up at the end of the glide.
    init?(roughly slots: Glide.Frames, real: Glide.Frames) {
        func edge(_ values: [CGFloat]) -> CGFloat? {
            // What most windows on that side agree on.
            Dictionary(grouping: values) { $0 }.max { ($0.value.count, -$0.key) < ($1.value.count, -$1.key) }?.key
        }
        let tiles = slots.compactMap { id, slot in real[id].map { (slot: slot, real: $0) } }
        guard tiles.count == slots.count, let left = edge(tiles.filter { $0.slot.minX < 0.001 }.map(\.real.minX)),
              let top = edge(tiles.filter { $0.slot.minY < 0.001 }.map(\.real.minY)),
              let right = edge(tiles.filter { $0.slot.maxX > 0.999 }.map(\.real.maxX)),
              let bottom = edge(tiles.filter { $0.slot.maxY > 0.999 }.map(\.real.maxY)), right > left, bottom > top else { return nil }
        area = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let gaps = tiles.flatMap { a in tiles.compactMap { b in abs(a.slot.maxX - b.slot.minX) < 0.001 ? b.real.minX - a.real.maxX : abs(a.slot.maxY - b.slot.minY) < 0.001 ? b.real.minY - a.real.maxY : nil } }
        gap = max(0, gaps.min() ?? 0)
    }

    /// Where OmniWM puts the windows: in their slots, except that a boundary moves to leave each side its minimum.
    func frames(_ slots: Glide.Frames, minimums: [CGWindowID: CGSize]) -> Glide.Frames {
        guard slots.keys.contains(where: { minimums[$0] != nil }) else { return slots.mapValues(frame) }
        typealias Tile = (id: CGWindowID, slot: CGRect)
        /// The two halves of a group, and where the boundary between them lies.
        func halves(_ group: [Tile], _ low: (CGRect) -> CGFloat, _ high: (CGRect) -> CGFloat) -> (cut: CGFloat, [Tile], [Tile])? {
            // Edges that should be equal can differ in the last digit; a cut there would leave one half empty.
            let edges = group.map { low($0.slot) }.sorted()
            for cut in edges where cut > edges[0] + 0.001 && group.allSatisfy({ high($0.slot) < cut + 0.001 || low($0.slot) > cut - 0.001 }) {
                return (cut, group.filter { low($0.slot) <= cut - 0.001 }, group.filter { low($0.slot) > cut - 0.001 })
            }
            return nil
        }
        func smallest(_ group: [Tile]) -> CGSize {
            if let (_, a, b) = halves(group, \.minX, \.maxX) {
                let (a, b) = (smallest(a), smallest(b))
                return CGSize(width: a.width + b.width, height: max(a.height, b.height))
            }
            if let (_, a, b) = halves(group, \.minY, \.maxY) {
                let (a, b) = (smallest(a), smallest(b))
                return CGSize(width: max(a.width, b.width), height: a.height + b.height)
            }
            guard let tile = group.first, let least = minimums[tile.id] else { return CGSize(width: 1, height: 1) }
            let whole = part(tile.slot), inside = frame(tile.slot)
            return CGSize(width: least.width + whole.width - inside.width, height: least.height + whole.height - inside.height)
        }
        func share(_ wanted: CGFloat, of length: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            a + b > length ? length * a / (a + b) : max(a, min(length - b, wanted))
        }
        var result: Glide.Frames = [:]
        func place(_ group: [Tile], in space: CGRect) {
            guard let first = group.first else { return }
            let old = part(group.dropFirst().reduce(first.slot) { $0.union($1.slot) })
            if let (cut, a, b) = halves(group, \.minX, \.maxX) {
                let width = share((area.minX + cut * area.width - old.minX) * space.width / old.width, of: space.width, smallest(a).width, smallest(b).width)
                place(a, in: CGRect(x: space.minX, y: space.minY, width: width, height: space.height))
                place(b, in: CGRect(x: space.minX + width, y: space.minY, width: space.width - width, height: space.height))
            } else if let (cut, a, b) = halves(group, \.minY, \.maxY) {
                let height = share((area.minY + cut * area.height - old.minY) * space.height / old.height, of: space.height, smallest(a).height, smallest(b).height)
                place(a, in: CGRect(x: space.minX, y: space.minY, width: space.width, height: height))
                place(b, in: CGRect(x: space.minX, y: space.minY + height, width: space.width, height: space.height - height))
            } else {
                let inside = frame(first.slot)
                result[first.id] = CGRect(x: space.minX + inside.minX - old.minX, y: space.minY + inside.minY - old.minY,
                                          width: space.width + inside.width - old.width, height: space.height + inside.height - old.height)
            }
        }
        place(slots.map { ($0.key, $0.value) }, in: area)
        return result
    }

    /// A slot's part of the area, gaps included.
    private func part(_ slot: CGRect) -> CGRect {
        CGRect(x: area.minX + slot.minX * area.width, y: area.minY + slot.minY * area.height, width: slot.width * area.width, height: slot.height * area.height)
    }

    func frame(_ slot: CGRect) -> CGRect {
        let left = slot.minX > 0.001 ? gap / 2 : 0, right = slot.maxX < 0.999 ? gap / 2 : 0
        let top = slot.minY > 0.001 ? gap / 2 : 0, bottom = slot.maxY < 0.999 ? gap / 2 : 0
        return CGRect(x: area.minX + slot.minX * area.width + left, y: area.minY + slot.minY * area.height + top,
                      width: slot.width * area.width - left - right, height: slot.height * area.height - top - bottom)
    }
}

extension CGRect {
    /// The same place, give or take the rounding to whole pixels.
    func isNear(_ other: CGRect, within slack: CGFloat = 2) -> Bool {
        abs(minX - other.minX) <= slack && abs(minY - other.minY) <= slack && abs(maxX - other.maxX) <= slack && abs(maxY - other.maxY) <= slack
    }
}

/// A window as macOS lists it.
private struct Window {
    let id: CGWindowID
    let layer: Int
    let owner: String
    let frame: CGRect
    let capturable: Bool

    init?(_ info: [String: Any]) {
        guard let id = info[kCGWindowNumber as String] as? CGWindowID, let layer = info[kCGWindowLayer as String] as? Int,
              info[kCGWindowOwnerPID as String] as? Int32 != getpid(), (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
        self.id = id
        self.layer = layer
        self.frame = frame
        owner = info[kCGWindowOwnerName as String] as? String ?? ""
        capturable = info[kCGWindowSharingState as String] as? Int != 0
    }

    /// Front to back.
    static func onScreen() -> [Window] {
        (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(Window.init)
    }

    static func frames(of ids: [CGWindowID]) -> Glide.Frames {
        var pointers = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let array = CFArrayCreate(nil, &pointers, pointers.count, nil),
              let list = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]] else { return [:] }
        return Dictionary(list.compactMap(Window.init).map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
    }
}

/// Where to stretch a window's picture when the window grows: the column and row near its right and bottom edges with the
/// least to see. Stretching text would draw streaks.
private enum Stretch {
    /// As `CALayer.contentsCenter` wants it. Takes a few milliseconds.
    static func center(of image: CGImage) -> CGRect {
        let column = plainest(image, near: CGRect(x: image.width - reach, y: 0, width: reach, height: image.height), across: true)
        let row = plainest(image, near: CGRect(x: 0, y: image.height - reach, width: image.width, height: reach), across: false)
        return CGRect(x: column, y: row, width: 0.01 / CGFloat(image.width), height: 0.01 / CGFloat(image.height))
    }

    /// Pixels looked at: far enough in to spare the window's round corners.
    private static let reach = 64

    private static func plainest(_ image: CGImage, near strip: CGRect, across: Bool) -> CGFloat {
        let length = across ? image.width : image.height, along = 200
        let width = across ? reach : along, height = across ? along : reach
        guard length > 2 * reach, let part = image.cropping(to: strip),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0.5 }
        context.interpolationQuality = .low
        context.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return 0.5 }
        // The window's own color is the shade there is most of. A line of nothing else is best: text has other shades, and
        // so does a scroll bar.
        var shades = [Int](repeating: 0, count: 32)
        for i in 0..<(width * height) { shades[Int(pixels[i] >> 3)] += 1 }
        let own = shades.indices.max { shades[$0] < shades[$1] }! * 8 + 4
        // Rows come top first.
        let busy = (0..<(reach - 4)).map { line in
            (0..<along).reduce(0) { sum, i in sum + max(0, abs(Int(pixels[across ? i * width + line : line * width + i]) - own) - 4) }
        }
        // The plainest wins; of those as good as equal, the one farthest in.
        let best = busy.firstIndex { $0 < busy.min()! + along / 2 }!
        return (CGFloat(length - reach + best) + 0.5) / CGFloat(length)
    }
}

/// Pictures of windows from SkyLight: about 3 ms for a full-size one, where ScreenCaptureKit takes tens.
private enum Capture {
    private typealias CaptureList = @convention(c) (Int32, UnsafePointer<CGWindowID>, UInt32, UInt32) -> Unmanaged<CFArray>?
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let captureList = dlsym(skyLight, "SLSHWCaptureWindowList").map { unsafeBitCast($0, to: CaptureList.self) }
    private static let connection = dlsym(skyLight, "SLSMainConnectionID").map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self)() }

    /// The windows as one picture, at full resolution and whole even where they reach off the screen.
    static func together(_ ids: [CGWindowID]) -> CGImage? {
        guard let captureList, let connection, !ids.isEmpty else { return nil }
        return (captureList(connection, ids, UInt32(ids.count), 1 << 8 | 1 << 11)?.takeRetainedValue() as? [CGImage])?.first
    }

    /// A picture of each, taken at the same time.
    static func each(_ ids: [CGWindowID]) -> [CGWindowID: CGImage] {
        var pictures: [CGWindowID: CGImage] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: ids.count) { i in
            guard let picture = together([ids[i]]) else { return }
            lock.withLock { pictures[ids[i]] = picture }
        }
        return pictures
    }
}

/// The wallpaper and desktop widgets, which show where a window has left. Kept between moves: taking the picture costs as
/// much as the windows do.
private enum Desktop {
    private static let lock = NSLock()
    private static var kept: (ids: [CGWindowID], display: CGDirectDisplayID, picture: CGImage)?

    static func picture(of ids: [CGWindowID], on display: CGDirectDisplayID) -> CGImage? {
        if let kept = lock.withLock({ kept }), kept.ids == ids, kept.display == display { return kept.picture }
        guard let picture = Capture.together(ids) else { return nil }
        lock.withLock { kept = (ids, display, picture) }
        return picture
    }

    /// After a move, so a new wallpaper shows from the second move on.
    static func renew() {
        guard let old = lock.withLock({ kept }), let picture = Capture.together(old.ids) else { return }
        lock.withLock { kept = (old.ids, old.display, picture) }
    }
}

/// The pictures on screen: a click-through panel over one display's windows, below its bars and menus. Main thread only.
private final class Stage {
    struct Item {
        /// Clips the pictures to the window's current frame.
        let frame: CALayer
        /// Windows that belong to this one: OmniWM's border around it.
        var riders: [CALayer] = []
        /// The window's size in its newest picture.
        var pictured: CGSize
    }

    let fit: TileFit
    private(set) var items: [CGWindowID: Item] = [:]
    /// New with every move, and never the same on two stages, so what an earlier move still has planned doesn't happen.
    /// 0 until the first glide.
    private(set) var turn = 0
    private static var turns = 0
    private let panel: NSPanel
    /// Holds everything, with y pointing down as in the frames. (AppKit sets the view's own layer's direction itself.)
    private let root = CALayer()
    private let origin: CGPoint
    /// Pixels per point in the pictures.
    private let scale: CGFloat

    init?(display: CGDirectDisplayID, screen: CGRect, fit: TileFit, backdrop: CGImage, tiles: Set<CGWindowID>, windows: [(Window, CGImage)]) {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let shown = NSScreen.screens.first(where: { $0.deviceDescription[key] as? CGDirectDisplayID == display }) else { return nil }
        self.fit = fit
        origin = screen.origin
        scale = shown.backingScaleFactor
        panel = NSPanel(contentRect: shown.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(NSWindow.Level.normal.rawValue + 1)
        // Not opaque, though it hides everything: apps stop drawing windows that an opaque one covers.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = NSView(frame: NSRect(origin: .zero, size: shown.frame.size))
        view.wantsLayer = true
        panel.contentView = view

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.isGeometryFlipped = true
        root.frame = CGRect(origin: .zero, size: screen.size)
        view.layer?.addSublayer(root)
        let desktop = CALayer()
        desktop.frame = CGRect(origin: .zero, size: screen.size)
        desktop.contents = backdrop
        desktop.zPosition = -2
        root.addSublayer(desktop)
        // Back to front. A window's border may come before the window itself.
        var others: [(CGRect, CALayer)] = []
        for (window, picture) in windows {
            let layer = CALayer()
            layer.anchorPoint = .zero
            layer.frame = local(window.frame)
            root.addSublayer(layer)
            if tiles.contains(window.id) {
                layer.masksToBounds = true
                items[window.id] = Item(frame: layer, pictured: window.frame.size)
                show(picture, size: window.frame.size, in: layer)
            } else {
                layer.contents = picture
                layer.contentsScale = scale
                others.append((layer.frame, layer))
            }
        }
        for (frame, layer) in others {
            guard let host = items.first(where: { $0.value.frame.frame.isNear(frame, within: 20) }) else { continue }
            // A border around a window: its corners and edges keep their size, its empty middle stretches.
            layer.contentsCenter = CGRect(x: 0.5, y: 0.5, width: 0.01 / frame.width, height: 0.01 / frame.height)
            items[host.key]?.riders.append(layer)
        }
        panel.orderFrontRegardless()
        CATransaction.commit()
        CATransaction.flush()
    }

    private func local(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: -origin.x, dy: -origin.y) }

    /// Change layers without Core Animation's own animations.
    private static func directly(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private func nextTurn() {
        Stage.turns += 1
        turn = Stage.turns
    }

    /// Stop what the last move still had planned: another one is coming.
    func hold() {
        nextTurn()
        Stage.directly {
            root.removeAllAnimations()
            root.opacity = 1
        }
    }

    func glide(to targets: Glide.Frames, speed: Double, keepingTurn: Bool = false) -> Int {
        // Closing a window holds the pictures still until it is gone.
        if turn == 0 { renewed = CACurrentMediaTime() }
        if !keepingTurn { nextTurn() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, item) in items {
            guard let target = targets[id].map(local) else {
                // Closed, or sent to another workspace.
                for layer in [item.frame] + item.riders where layer.opacity > 0 {
                    layer.opacity = 0
                    layer.zPosition = -1   // under the windows that take its place
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 1
                    fade.duration = 0.12 / speed
                    layer.add(fade, forKey: nil)
                }
                continue
            }
            let old = item.frame.frame
            for rider in item.riders {
                let f = rider.frame
                move(rider, to: CGRect(x: target.minX + f.minX - old.minX, y: target.minY + f.minY - old.minY,
                                       width: target.width + f.width - old.width, height: target.height + f.height - old.height), speed)
            }
            move(item.frame, to: target, speed)
            for picture in item.frame.sublayers ?? [] {
                guard let size = (picture.value(forKey: "picturedSize") as? NSValue)?.sizeValue else { continue }
                move(picture, to: CGRect(x: 0, y: 0, width: max(size.width, target.width), height: max(size.height, target.height)), speed)
            }
        }
        self.speed = speed
        CATransaction.commit()
        CATransaction.flush()
        return turn
    }

    private var speed = 1.0
    private var renewed = CACurrentMediaTime()

    /// Seconds since the pictures were last taken.
    var age: Double { CACurrentMediaTime() - renewed }

    /// A window's look at its new size, blended in over the older picture.
    func renew(_ id: CGWindowID, _ picture: CGImage) {
        guard let item = items[id] else { return }
        // The window may have changed size again since anyone asked, so only the picture knows how large it was.
        let size = CGSize(width: CGFloat(picture.width) / scale, height: CGFloat(picture.height) / scale)
        items[id]?.pictured = size
        renewed = CACurrentMediaTime()
        let older = item.frame.sublayers ?? []
        Stage.directly {
            let layer = show(picture, size: size, in: item.frame)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = Glide.blending
            layer.add(fade, forKey: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Glide.blending + 0.05) {
            Stage.directly { older.forEach { $0.removeFromSuperlayer() } }
        }
    }

    /// The window's top left stays crisp while it grows or shrinks: a smaller frame cuts the picture off, and a larger one
    /// stretches one column and one row near its right and bottom edges, until a new picture comes.
    @discardableResult
    private func show(_ picture: CGImage, size: CGSize, in frame: CALayer) -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        layer.contents = picture
        layer.contentsScale = scale
        layer.contentsCenter = CGRect(x: 1 - 32 / size.width, y: 1 - 32 / size.height, width: 0.01 / size.width, height: 0.01 / size.height)
        // Ready a frame or two into the glide, when hardly anything is stretched yet.
        DispatchQueue.global(qos: .userInteractive).async {
            let center = Stretch.center(of: picture)
            DispatchQueue.main.async { Stage.directly { layer.contentsCenter = center } }
        }
        layer.setValue(NSValue(size: size), forKey: "picturedSize")
        let target = frame.bounds.size, now = (frame.presentation() ?? frame).bounds.size
        layer.frame = CGRect(x: 0, y: 0, width: max(size.width, now.width), height: max(size.height, now.height))
        frame.addSublayer(layer)
        move(layer, to: CGRect(x: 0, y: 0, width: max(size.width, target.width), height: max(size.height, target.height)), speed)
        return layer
    }

    /// Glide a layer to a new frame. Each move adds only the distance it changes, so a second one while the first still
    /// runs bends the path instead of stopping it.
    private func move(_ layer: CALayer, to frame: CGRect, _ speed: Double) {
        let old = layer.frame
        guard old != frame else { return }
        layer.frame = frame
        func animate(_ path: String, from: NSValue, to: NSValue) {
            let spring = CASpringAnimation(keyPath: path)
            // Critically damped: it starts softly, never overshoots, and has 0.3% of the way left after `Glide.length`.
            let rate = 2 * Double.pi / (0.2 / speed)
            spring.stiffness = rate * rate
            spring.damping = 2 * rate
            spring.duration = 0.35 / speed
            spring.isAdditive = true
            spring.fillMode = .backwards
            spring.fromValue = from
            spring.toValue = to
            spring.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            layer.add(spring, forKey: nil)
        }
        if old.origin != frame.origin {
            animate("position", from: NSValue(point: CGPoint(x: old.minX - frame.minX, y: old.minY - frame.minY)), to: NSValue(point: .zero))
        }
        if old.size != frame.size {
            animate("bounds.size", from: NSValue(size: CGSize(width: old.width - frame.width, height: old.height - frame.height)), to: NSValue(size: .zero))
        }
    }

    func fade(_ seconds: Double) {
        Stage.directly {
            root.opacity = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.duration = seconds
            root.add(fade, forKey: nil)
        }
    }

    func remove() {
        nextTurn()
        panel.orderOut(nil)
    }
}
