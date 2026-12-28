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

    /// Where OmniWM has the tiles of a workspace.
    struct Layout {
        /// Parts of a 1 by 1 square, y pointing down.
        var slots: Frames = [:]
        /// A fullscreen one, over the others.
        var filling: CGWindowID?

        var windows: Set<CGWindowID> { Set(slots.keys).union(filling.map { [$0] } ?? []) }
    }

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
    /// For a change that takes a while, the pictures set off for the slots it is `expecting`. If that turns out wrong
    /// they go where the windows are, and the next one like it waits, for that app (it may ask before it closes).
    static func run(_ before: Layout, expecting: Layout? = nil, plain: () -> Void, change: () -> Layout?) {
        guard ready, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let fit = cover(before) else {
            uncover()
            return plain()
        }
        let apps = expecting.map { Set(Window.described(Array(before.windows.subtracting($0.windows))).map(\.owner)) } ?? []
        let early = expecting.flatMap { apps.isDisjoint(with: surprising) ? $0 : nil }
        if let early { DispatchQueue.main.sync { _ = stage.map { $0.glide(to: targets(early, fit, $0), speed: speed, front: early.filling) } } }
        let result = change()
        if let expecting {
            if result?.windows == expecting.windows { surprising.subtract(apps) } else { surprising.formUnion(apps) }
        }
        guard let now = result else {
            guard early != nil else { return uncover() }
            return DispatchQueue.main.async { stage.map { clear($0, over: 0.12) } }
        }
        let gliding = DispatchQueue.main.sync { () -> (targets: Frames, turn: Int)? in
            guard let stage else { return nil }
            let targets = targets(now, fit, stage)
            if early != nil { stage.renewed = CACurrentMediaTime() }   // the real windows only set off now
            return (targets, stage.glide(to: targets, speed: speed, front: now.filling))
        }
        guard let gliding else { return }
        queue.async { watch(gliding.targets, slots: now.slots, fit: fit, turn: gliding.turn) }
    }

    /// Main thread.
    private static func targets(_ layout: Layout, _ fit: TileFit, _ stage: Stage) -> Frames {
        var frames = fit.frames(layout.slots, minimums: minimums)
        if let id = layout.filling { frames[id] = stage.free }
        return frames
    }

    /// Apps whose last window to close didn't go as expected. On Dispatchers.omniQueue only.
    private static var surprising: Set<String> = []

    /// The windows and dialogs on screen, other than HyprMac's own.
    static func windowsOnScreen() -> Set<CGWindowID> {
        Set(Window.onScreen().filter { (0..<20).contains($0.layer) }.map(\.id))
    }

    /// A switch from one workspace to another on the same display, by OmniWM's names for them.
    struct Trip {
        let from: String
        /// This workspace's tiles; none when OmniWM doesn't say.
        let places: Layout
        let leaving: Set<CGWindowID>
        let to: String
        let coming: [CGWindowID]
        /// Those of `coming` that OmniWM tiles.
        let tiles: Set<CGWindowID>
        /// The window that will have the focus there.
        let focus: CGWindowID?
        /// A window that moves to that workspace too, and stays in sight.
        let carried: CGWindowID?
        let forward: Bool
        let display: CGDirectDisplayID
    }

    /// Cover the windows, have `change` switch the workspace, and slide from pictures of the one to pictures of the other,
    /// whose windows can be pictured where they are parked, at the edge of the screen. The slide starts before `change`
    /// with every window where it was last seen, and what that got wrong glides into place on the way; it waits for
    /// `change` only where a window was never seen. False, before `change`, where pictures can't be used.
    static func slide(_ trip: Trip, change: () -> Frames?) -> Bool {
        guard ready, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        // Quick presses: the pages are there, and there is nothing to look up.
        let kept = DispatchQueue.main.sync { () -> (fit: TileFit?, pictured: Bool) in
            guard let stage, stage.shows(trip) else { return (nil, false) }
            stage.hold()
            return (stage.fit, stage.page(of: trip) != nil)
        }
        let fit: TileFit
        var coming: [Window] = [], pictures: [CGWindowID: Picture] = [:], old: [CGWindowID] = []
        if let known = kept.fit, kept.pictured {
            fit = known
        } else {
            let windows = Window.onScreen(), listed = Set(windows.map(\.id))
            // OmniWM hides some windows instead of parking them: its own, for one.
            coming = windows.filter { trip.coming.contains($0.id) } + Window.described(trip.coming.filter { !listed.contains($0) }).filter { Album.look($0) != nil }
            // Nobody says where OmniWM will put a floating window that was never seen.
            guard coming.allSatisfy(\.capturable), DispatchQueue.main.sync(execute: {
                coming.allSatisfy { trip.tiles.contains($0.id) || Stage.home(of: $0, on: CGDisplayBounds(trip.display)) != nil }
            }), let known = kept.fit ?? raise(over: trip.places, on: trip.display, windows) else { return false }
            fit = known
            for window in coming {
                guard let look = Album.look(window) else { continue }
                pictures[window.id] = look.picture
                if look.age > 1, listed.contains(window.id) { old.append(window.id) }
            }
            let new = Capture.each(coming.map(\.id).filter { pictures[$0] == nil })
            Album.keep(new)
            pictures.merge(new) { a, _ in a }
        }
        var start = DispatchTime.now().uptimeNanoseconds
        func begin(_ stage: Stage, _ targets: Frames) -> Int {
            start = DispatchTime.now().uptimeNanoseconds
            return stage.slide(trip, coming.reversed().compactMap { w in pictures[w.id].map { (w, $0) } }, to: targets, speed: speed)
        }
        let begun = DispatchQueue.main.sync { stage.flatMap { $0.knows(trip, coming) ? begin($0, [:]) : nil } }
        guard let slots = change() else {
            uncover()
            return true
        }
        let sliding = DispatchQueue.main.sync { () -> (targets: Frames, turn: Int)? in
            guard let stage else { return nil }
            let targets = fit.frames(slots, minimums: minimums)
            return (targets, begun == nil ? begin(stage, targets) : stage.glide(to: targets, speed: speed, keepingTurn: true))
        }
        if let sliding {
            queue.async { [start] in
                refresh(old, turn: sliding.turn)
                watch(sliding.targets, slots: slots, fit: fit, turn: sliding.turn, since: start, coming: trip.coming, leaving: trip.leaving)
            }
        }
        return true
    }

    /// Take the pictures away now, for anything that shows other windows (a scratchpad, say).
    static func uncover() {
        guard wanted else { return }
        DispatchQueue.main.async {
            stage?.remove()
            stage = nil
            primed?.stage.remove()
            primed = nil
        }
    }

    private static let queue = DispatchQueue(label: "hyprmac.glide", qos: .userInteractive)
    /// Main thread only.
    private static var stage: Stage?
    /// Windows that refused to be as small as their slot, and the size they kept. OmniWM knows these but doesn't say.
    /// Main thread only.
    private static var minimums: [CGWindowID: CGSize] = [:]
    /// The last layout that was measured, per display: windows still moving can't be measured.
    private static var fits: [CGDirectDisplayID: TileFit] = [:]
    /// The same, roughly, for windows that never fill their slots exactly.
    private static var guesses: [CGDirectDisplayID: TileFit] = [:]

    /// Put pictures over the windows, or keep the ones a move a moment ago left there. nil: the plain way it is.
    private static func cover(_ places: Layout) -> TileFit? {
        let kept = DispatchQueue.main.sync { () -> TileFit? in
            guard let stage, stage.fit != nil, places.windows.allSatisfy({ stage.items[$0] != nil }) else { return nil }
            stage.hold()
            return stage.fit
        }
        if let kept { return kept }
        let windows = Window.onScreen()
        guard let middle = windows.first(where: { places.windows.contains($0.id) }).map({ CGPoint(x: $0.frame.midX, y: $0.frame.midY) }) else { return nil }
        var display = CGDirectDisplayID(), count: UInt32 = 0
        guard CGGetDisplaysWithPoint(middle, 1, &display, &count) == .success, count == 1 else { return nil }
        return raise(over: places, on: display, windows)
    }

    /// Put pictures over the windows of a display: the ones `prime` has ready, or new ones.
    private static func raise(over places: Layout, on display: CGDirectDisplayID, _ windows: [Window]) -> TileFit? {
        let slots = places.slots, tiles = windows.filter { slots[$0.id] != nil }
        guard tiles.count == slots.count, let scene = Scene(windows, places, on: display) else { return nil }
        let real = Dictionary(uniqueKeysWithValues: tiles.map { ($0.id, $0.frame) })
        var exact = TileFit(slots: slots, real: real)
        if tiles.count == 1, let known = fits[display] { exact?.gap = known.gap }   // one window shows no gap
        if let exact { fits[display] = exact }
        if exact == nil, let guess = TileFit(roughly: slots, real: real) { guesses[display] = guess }
        guard let fit = exact ?? fits[display] ?? guesses[display] else { return nil }   // an empty workspace has to know from before
        _ = priming.wait(timeout: .now() + 0.5)   // sooner done than new ones, which would wait in the same line
        let ready = DispatchQueue.main.sync { () -> Bool in
            guard let primed, primed.scene == scene, CACurrentMediaTime() - primed.taken < 0.8 else { return false }
            stage?.remove()
            stage = primed.stage
            Glide.primed = nil
            stage?.fit = fit
            stage?.hold()
            return true
        }
        if ready { return fit }
        guard let (pictures, backdrop) = scene.pictures() else { return nil }
        return DispatchQueue.main.sync {
            stage?.remove()
            stage = Stage(scene, pictures, backdrop)
            stage?.fit = fit
            stage?.hold()
            return stage?.fit
        }
    }

    /// New pictures of windows on the page that slides in, for the ones whose last look is a while ago.
    private static func refresh(_ ids: [CGWindowID], turn: Int) {
        for id in ids {
            guard DispatchQueue.main.sync(execute: { stage?.turn == turn }), let picture = Capture.each([id])[id] else { return }
            Album.keep([id: picture])
            DispatchQueue.main.async { if let stage, stage.turn == turn { stage.renew(id, picture) } }
        }
    }

    // MARK: getting ready while the super key is held

    /// What `prime` needs from OmniWM: the workspace on screen, and the windows of the others, the likeliest first.
    struct Sight {
        let places: Layout
        let display: CGDirectDisplayID
        let elsewhere: [CGWindowID]
    }

    private static let early = DispatchQueue(label: "hyprmac.glide.early", qos: .userInteractive)
    private static let priming = DispatchGroup()
    /// Pictures over the windows as they are now, ready to move but not shown yet. Main thread only.
    private static var primed: (stage: Stage, scene: Scene, taken: Double)?
    /// The super key is down. Main thread only.
    private static var held = false
    /// Counts its presses, so that work for an earlier one stops. Main thread only.
    private static var press = 0
    private static var sight: () -> Sight? = { nil }

    /// The super key went down or up. It goes down some 100 ms before the key that moves something, which is enough to
    /// have the pictures ready: the move then starts with the next frame. (Main thread.)
    static func hold(_ down: Bool, _ look: @escaping () -> Sight?) {
        guard ready else { return }
        held = down
        press += 1
        let mine = press
        sight = look
        if down { return prime(mine) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard press == mine else { return }
            primed?.stage.remove()
            primed = nil
        }
    }

    /// Something may have changed while the key is down, the focus say: get ready again once that has settled. (Any thread.)
    static func settle() {
        guard ready else { return }
        DispatchQueue.main.async {
            guard held else { return }
            press += 1
            let mine = press
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { prime(mine) }
        }
    }

    /// Get ready once for nothing: the first pictures after a start take three times as long as later ones.
    static func warmUp(_ look: @escaping () -> Sight?) {
        early.asyncAfter(deadline: .now() + 2) {
            guard ready, let view = look() else { return }
            prepare(view)
            DispatchQueue.main.async {
                guard !held else { return }
                primed?.stage.remove()
                primed = nil
            }
        }
    }

    /// Whether pictures are on screen now.
    static var isShowing: Bool { DispatchQueue.main.sync { stage?.fit != nil } }

    /// Get pictures ready, and again now and then while the key stays down, so they don't get old. (Main thread.)
    private static func prime(_ mine: Int, again: Int = 6) {
        guard held, press == mine, stage == nil, again > 0 else { return }
        priming.enter()
        early.async { [sight] in
            let view = sight()
            if let view { prepare(view) }
            priming.leave()
            Desktop.renew()
            Album.tidy()
            for window in view.map({ v in Window.onScreen().filter { v.elsewhere.prefix(8).contains($0.id) } }) ?? [] where Album.look(window).map({ $0.age > 1 }) ?? true {
                guard DispatchQueue.main.sync(execute: { held && press == mine && stage == nil }) else { break }
                Album.keep(Capture.each([window.id]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { prime(mine, again: again - 1) }
        }
    }

    private static func prepare(_ view: Sight) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let windows = Window.onScreen()
        guard let scene = Scene(windows, view.places, on: view.display), let (pictures, backdrop) = scene.pictures() else { return }
        let taken = CACurrentMediaTime()
        DispatchQueue.main.sync {
            guard stage == nil else { return }
            primed?.stage.remove()
            primed = Stage(scene, pictures, backdrop).map { ($0, scene, taken) }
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
    /// After a slide, `coming` and `leaving` are the windows of the two workspaces.
    private static func watch(_ aim: Frames, slots: Frames, fit: TileFit, turn: Int, since start: UInt64 = DispatchTime.now().uptimeNanoseconds,
                              coming: [CGWindowID] = [], leaving: Set<CGWindowID>? = nil) {
        var targets = aim
        let ids = Array(targets.keys)
        guard let (sizes, screen) = DispatchQueue.main.sync(execute: { stage.flatMap { $0.turn == turn ? ($0.items.mapValues(\.pictured), $0.screen) : nil } }) else { return }
        var pictured = sizes
        var end = length, still = 0
        var last: Frames = [:]
        while true {
            usleep(8_000)
            guard let age = DispatchQueue.main.sync(execute: { stage?.turn == turn ? stage?.age : nil }) else { return }
            let now = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let real = Window.frames(of: ids)
            still = real == last ? still + 1 : 0
            last = real
            // After a slide, windows count from when OmniWM has fetched them from the edge of the screen.
            let arrived = leaving == nil || (real.values.allSatisfy { $0.isSeen(on: screen) }
                && (now > 0.5 || Window.frames(of: coming).values.allSatisfy { $0.isSeen(on: screen) }
                    && !Window.frames(of: Array(leaving!)).values.contains { $0.isSeen(on: screen) }))
            let there = arrived && ids.allSatisfy { id in real[id].map { $0.isNear(targets[id]!) } ?? true }
            let close = there || ids.allSatisfy { id in real[id].map { $0.isNear(targets[id]!, within: tolerance) } ?? true }
            let resized = real.filter { id, frame in
                pictured[id].map { abs($0.width - frame.width) > 1 || abs($0.height - frame.height) > 1 } ?? false
            }
            // A picture taken while the app still follows a resize can catch it half drawn, so wait for the end of it; only
            // a held resize key goes on long enough to need one before that.
            if now > (leaving == nil ? 1.5 : 0.8) {
                break   // An app that never gets there.
            } else if !resized.isEmpty, (there && still > 0) || age > 0.25 {
                let pictures = Capture.each(Array(resized.keys))
                Album.keep(pictures)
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
            } else if !there, arrived, still >= (close ? 3 : 8), close || now > 0.2 {
                // A window keeps to its own sizes: glide on to where they all really are.
                targets.merge(real) { $1 }
                DispatchQueue.main.async {
                    for (id, frame) in real {
                        guard let slot = slots[id].map(fit.frame) else { continue }
                        let known = minimums[id] ?? .zero
                        let least = CGSize(width: minimum(frame.width, slot.width, known.width), height: minimum(frame.height, slot.height, known.height))
                        minimums[id] = least == .zero ? nil : least
                    }
                    guard let stage, stage.turn == turn else { return }
                    _ = stage.glide(to: targets, speed: speed, keepingTurn: true)
                }
                end = max(end, now + length / 2)
            }
        }
        DispatchQueue.main.async {
            guard let stage, stage.turn == turn else { return }
            clear(stage, over: clearing)
        }
    }

    /// Let the windows show through, unless another move comes in between. (Main thread.)
    private static func clear(_ stage: Stage, over seconds: Double) {
        let turn = stage.turn
        stage.fade(seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.01) {
            guard Glide.stage === stage, stage.turn == turn else { return }
            stage.remove()
            Glide.stage = nil
            if held { prime(press) } else { queue.async { Desktop.renew() } }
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
    /// Windows of other workspaces are parked at the edge of the screen with a pixel or two showing.
    func isSeen(on screen: CGRect) -> Bool {
        let part = intersection(screen)
        return part.width > 4 && part.height > 4
    }

    /// The same place, give or take the rounding to whole pixels.
    func isNear(_ other: CGRect, within slack: CGFloat = 2) -> Bool {
        abs(minX - other.minX) <= slack && abs(minY - other.minY) <= slack && abs(maxX - other.maxX) <= slack && abs(maxY - other.maxY) <= slack
    }
}

/// A window as macOS lists it.
private struct Window: Equatable {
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

    func isSeen(on screen: CGRect) -> Bool { frame.isSeen(on: screen) }

    /// Front to back.
    static func onScreen() -> [Window] {
        (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(Window.init)
    }

    /// These windows, on screen or not.
    static func described(_ ids: [CGWindowID]) -> [Window] {
        var pointers = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard !ids.isEmpty, let array = CFArrayCreate(nil, &pointers, pointers.count, nil),
              let list = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]] else { return [] }
        return list.compactMap(Window.init)
    }

    static func frames(of ids: [CGWindowID]) -> Glide.Frames {
        Dictionary(described(ids).map { ($0.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
    }
}

/// The windows of a display that pictures have to cover.
private struct Scene: Equatable {
    let display: CGDirectDisplayID
    let screen: CGRect
    /// The part of the screen without bars. They stay live.
    let free: CGRect
    /// Front to back.
    let windows: [Window]
    /// Those of them that OmniWM tiles.
    let tiles: Set<CGWindowID>
    /// The fullscreen one of these.
    let filling: CGWindowID?
    let desktop: [CGWindowID]

    init?(_ all: [Window], _ places: Glide.Layout, on display: CGDirectDisplayID) {
        let screen = CGDisplayBounds(display), seen = all.filter { $0.isSeen(on: screen) }
        let bars = seen.filter { $0.layer >= 0 && $0.frame.width > screen.width * 0.8 && $0.frame.height < 80 && ($0.frame.minY <= screen.minY || $0.frame.maxY >= screen.maxY) }
        let top = bars.filter { $0.frame.minY <= screen.minY }.map(\.frame.maxY).max() ?? screen.minY
        let bottom = bars.filter { $0.frame.minY > screen.minY }.map(\.frame.minY).min() ?? screen.maxY
        let shown = seen.filter { w in w.layer == 0 && !bars.contains { $0.id == w.id } }
        // A window that may not be captured would turn blank.
        guard shown.count <= 12, shown.allSatisfy(\.capturable) else { return nil }
        self.display = display
        self.screen = screen
        free = CGRect(x: screen.minX, y: top, width: screen.width, height: bottom - top)
        windows = shown
        tiles = places.windows
        filling = places.filling
        desktop = seen.filter { $0.layer < 0 && $0.owner != "Window Server" }.map(\.id)
    }

    /// A picture of every window, and of the desktop. Tiles don't overlap, so one picture does for all but a fullscreen one.
    func pictures() -> (windows: [CGWindowID: Picture], desktop: CGImage)? {
        let tiled = windows.filter { tiles.contains($0.id) && $0.id != filling }, others = windows.filter { !tiles.contains($0.id) }
        let borders = others.filter { w in w.owner == "OmniWM" && tiled.contains { $0.frame.isNear(w.frame, within: 20) } }
        let loose = others.filter { w in !borders.contains { $0.id == w.id } }
        var parts = [[CGWindowID: Picture]](repeating: [:], count: 3), backdrop: CGImage?
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            switch i {
            case 0: let p = Capture.once(tiled) ?? Capture.each(tiled.map(\.id)); lock.withLock { parts[0] = p }
            case 1: let p = Capture.once(loose) ?? Capture.each(loose.map(\.id)); lock.withLock { parts[1] = p }
            case 2: let p = Capture.each(borders.map(\.id) + (filling.map { [$0] } ?? [])); lock.withLock { parts[2] = p }
            default: let p = Desktop.picture(of: desktop, on: display); lock.withLock { backdrop = p }
            }
        }
        let pictures = parts.reduce([:]) { $0.merging($1) { a, _ in a } }
        guard let backdrop, tiles.allSatisfy({ pictures[$0] != nil }) else { return nil }
        Album.keep(pictures.filter { page in !borders.contains { $0.id == page.key } })
        return (pictures, backdrop)
    }
}

/// Where to stretch a window's picture when the window grows: the column and row near its right and bottom edges with the
/// least to see. Stretching text would draw streaks.
private enum Stretch {
    /// As `CALayer.contentsCenter` wants it. Takes a few milliseconds.
    static func center(of picture: Picture) -> CGRect {
        guard let image = picture.image.cropping(to: picture.part) else { return CGRect(x: 0.5, y: 0.5, width: 0, height: 0) }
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

/// A window's look: its part of a picture, which may show others too.
private struct Picture {
    let image: CGImage
    /// In pixels, from the top left.
    let part: CGRect

    init(_ image: CGImage, part: CGRect? = nil) {
        self.image = image
        self.part = part ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
    }

    /// As `CALayer.contentsRect` wants it.
    var share: CGRect {
        CGRect(x: part.minX / CGFloat(image.width), y: part.minY / CGFloat(image.height), width: part.width / CGFloat(image.width), height: part.height / CGFloat(image.height))
    }

    func size(_ scale: CGFloat) -> CGSize { CGSize(width: part.width / scale, height: part.height / scale) }
}

/// Pictures of windows from SkyLight. Each takes WindowServer about 8 ms on a 120 Hz screen, however small, and it takes them
/// one after the other; ScreenCaptureKit needs tens.
private enum Capture {
    private typealias CaptureList = @convention(c) (Int32, UnsafePointer<CGWindowID>, UInt32, UInt32) -> Unmanaged<CFArray>?
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let captureList = dlsym(skyLight, "SLSHWCaptureWindowList").map { unsafeBitCast($0, to: CaptureList.self) }
    private static let connection = dlsym(skyLight, "SLSMainConnectionID").map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self)() }

    /// The windows as one picture, at full resolution and whole even where they reach off the screen (`1 << 15`; without it
    /// a parked window is the pixel that shows).
    static func together(_ ids: [CGWindowID]) -> CGImage? {
        guard let captureList, let connection, !ids.isEmpty else { return nil }
        return (captureList(connection, ids, UInt32(ids.count), 1 << 8 | 1 << 11 | 1 << 15)?.takeRetainedValue() as? [CGImage])?.first
    }

    /// A picture of each.
    static func each(_ ids: [CGWindowID]) -> [CGWindowID: Picture] {
        var pictures: [CGWindowID: Picture] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: ids.count) { i in
            guard let picture = together([ids[i]]) else { return }
            lock.withLock { pictures[ids[i]] = Picture(picture) }
        }
        return pictures
    }

    /// One picture of all, cut into a part for each. Windows that overlap would show in each other's, so nil for those.
    static func once(_ windows: [Window]) -> [CGWindowID: Picture]? {
        guard let first = windows.first else { return [:] }
        for (i, a) in windows.enumerated() {
            for b in windows.dropFirst(i + 1) where a.frame.isSeen(on: b.frame) { return nil }
        }
        let all = windows.reduce(first.frame) { $0.union($1.frame) }
        guard let image = together(windows.map(\.id)) else { return nil }
        let scale = CGFloat(image.width) / all.width
        guard scale == scale.rounded(), CGFloat(image.height) == all.height * scale else { return nil }
        return Dictionary(windows.map { w in
            (w.id, Picture(image, part: CGRect(x: (w.frame.minX - all.minX) * scale, y: (w.frame.minY - all.minY) * scale, width: w.frame.width * scale, height: w.frame.height * scale)))
        }, uniquingKeysWith: { a, _ in a })
    }
}

/// Each window's newest picture. The windows of a workspace were in sight when it was left, so on the way back there is
/// nothing to wait for.
private enum Album {
    private static let lock = NSLock()
    private static var pages: [CGWindowID: (picture: Picture, taken: Double)] = [:]
    /// What the pictures may take up together. Full-screen ones are about 24 MB on a MacBook.
    private static let most = 200_000_000

    static func keep(_ pictures: [CGWindowID: Picture]) {
        let now = CACurrentMediaTime()
        lock.withLock {
            for (id, picture) in pictures { pages[id] = (picture, now) }
            // Several windows can share one picture, which goes with the last of them.
            var size = 0, seen = Set<ObjectIdentifier>()
            for (id, page) in pages.sorted(by: { $0.value.taken > $1.value.taken }) {
                if seen.insert(ObjectIdentifier(page.picture.image)).inserted { size += page.picture.image.bytesPerRow * page.picture.image.height }
                if size > most { pages[id] = nil }
            }
        }
    }

    /// The window as it looked last, if it still has that size, and how many seconds ago that was.
    static func look(_ window: Window) -> (picture: Picture, age: Double)? {
        guard let page = lock.withLock({ pages[window.id] }) else { return nil }
        let scale = page.picture.part.width / window.frame.width
        guard scale == scale.rounded(), page.picture.part.height == window.frame.height * scale else { return nil }
        return (page.picture, CACurrentMediaTime() - page.taken)
    }

    /// Forget the windows that are gone.
    static func tidy() {
        let there = Set(Window.described(lock.withLock { Array(pages.keys) }).map(\.id))
        lock.withLock { pages = pages.filter { there.contains($0.key) } }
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

/// The pictures on screen: a click-through panel over one display's windows, below its bars and menus. Workspaces are pages
/// side by side on a strip, and a slide moves the strip. Main thread only.
private final class Stage {
    struct Item {
        /// Clips the pictures to the window's current frame.
        let frame: CALayer
        /// Windows that belong to this one: OmniWM's border around it.
        var riders: [CALayer] = []
        /// The window's size in its newest picture.
        var pictured: CGSize
    }

    private struct Page {
        let layer = CALayer()
        /// Where it is on the strip.
        let place: Int
        /// OmniWM's name for the workspace. A move doesn't say.
        var workspace: String?
        var windows: Set<CGWindowID> = []
        var items: [CGWindowID: Item] = [:]
    }

    /// Set once the pictures are shown.
    var fit: TileFit?
    let screen: CGRect
    /// The part without bars, which a fullscreen window fills.
    let free: CGRect
    private let display: CGDirectDisplayID
    private var pages = [Page(place: 0)]
    /// The page on screen, or on its way there.
    private var current = 0
    private(set) var items: [CGWindowID: Item] {
        get { pages[current].items }
        set { pages[current].items = newValue }
    }
    /// New with every move, and never the same on two stages, so what an earlier move still has planned doesn't happen.
    /// 0 until the first glide.
    private(set) var turn = 0
    private static var turns = 0
    private let panel: NSPanel
    /// Holds everything, cut off at the bars, with y pointing down as in the frames. (AppKit sets the view's own layer's direction itself.)
    private let root = CALayer()
    private let strip = CALayer()
    /// From one page to the next: a screen, and a bit of desktop between them.
    private var stride: CGFloat { screen.width + 40 }
    /// Pixels per point in the pictures.
    private let scale: CGFloat
    /// OmniWM's border around the focused window as last seen, and how far it reaches beyond the window.
    private static var border: (picture: Picture, reach: CGFloat)?

    /// Not shown before `hold()`.
    init?(_ scene: Scene, _ pictures: [CGWindowID: Picture], _ backdrop: CGImage) {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let shown = NSScreen.screens.first(where: { $0.deviceDescription[key] as? CGDirectDisplayID == scene.display }) else { return nil }
        screen = scene.screen
        display = scene.display
        scale = shown.backingScaleFactor
        free = scene.free
        let tiles = scene.tiles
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
        root.frame = CGRect(x: 0, y: screen.maxY - free.maxY, width: free.width, height: free.height)   // y points up here
        root.bounds = local(free)
        root.masksToBounds = true
        root.opacity = 0
        view.layer?.addSublayer(root)
        let desktop = CALayer()
        desktop.frame = CGRect(origin: .zero, size: screen.size)
        desktop.contents = backdrop
        root.addSublayer(desktop)
        strip.anchorPoint = .zero
        root.addSublayer(strip)
        strip.addSublayer(pages[0].layer)
        // Back to front. A window's border may come before the window itself.
        var borders: [(CGRect, CALayer, Picture)] = []
        for window in scene.windows.reversed() {
            guard let picture = pictures[window.id] else { continue }
            let layer = CALayer()
            layer.anchorPoint = .zero
            layer.frame = local(window.frame)
            pages[0].layer.addSublayer(layer)
            Stage.homes[window.id] = window.frame
            if tiles.contains(window.id) {
                layer.masksToBounds = true
                items[window.id] = Item(frame: layer, pictured: window.frame.size)
                show(picture, size: window.frame.size, in: layer)
            } else {
                fill(layer, picture)
                if window.owner == "OmniWM" { borders.append((layer.frame, layer, picture)) }
            }
        }
        for (frame, layer, picture) in borders {
            guard let host = items.first(where: { $0.value.frame.frame.isNear(frame, within: 20) }) else { continue }
            // A border around a window: its corners and edges keep their size, its empty middle stretches.
            layer.contentsCenter = CGRect(x: 0.5, y: 0.5, width: 0.01 / frame.width, height: 0.01 / frame.height)
            items[host.key]?.riders.append(layer)
            Stage.border = (picture, host.value.frame.frame.minX - frame.minX)
        }
        panel.orderFrontRegardless()
        CATransaction.commit()
        CATransaction.flush()
    }

    private func local(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: -screen.minX, dy: -screen.minY) }

    /// Where windows were when last seen, for when their workspace comes back.
    private static var homes: [CGWindowID: CGRect] = [:] {
        didSet { if homes.count > 200 { homes = [:] } }
    }

    /// The place a parked window left, unless it has changed size since.
    static func home(of window: Window, on screen: CGRect) -> CGRect? {
        if let home = homes[window.id], home.size == window.frame.size { return home }
        // Parking moves a window sideways only, so there is just one place for a fullscreen one.
        return window.frame.width > screen.width - 4 ? window.frame.offsetBy(dx: screen.midX - window.frame.midX, dy: 0) : nil
    }

    /// The same, or where one that was never seen has to be: as wide as all the tiles together, there is only one place.
    private func spot(of window: Window) -> CGRect? {
        if let home = Stage.home(of: window, on: screen) { return home }
        guard let area = fit?.area, abs(window.frame.width - area.width) < 2 else { return nil }
        return window.frame.offsetBy(dx: area.minX - window.frame.minX, dy: 0)
    }

    /// Whether a slide can start before OmniWM says where the windows go.
    func knows(_ trip: Glide.Trip, _ coming: [Window]) -> Bool {
        page(of: trip) != nil || coming.allSatisfy { !trip.tiles.contains($0.id) || spot(of: $0) != nil }
    }

    /// Whether the page on screen is the workspace a slide starts from.
    func shows(_ trip: Glide.Trip) -> Bool {
        guard display == trip.display, let page = pages.indices.contains(current) ? pages[current] : nil else { return false }
        return (page.workspace ?? trip.from) == trip.from && (trip.carried.map { page.items[$0] != nil } ?? true)
    }

    /// The page of the workspace a slide goes to, if it is still on the strip with the same windows.
    func page(of trip: Glide.Trip) -> Int? {
        trip.carried != nil ? nil : pages.firstIndex { $0.workspace == trip.to && $0.windows == Set(trip.coming) }
    }

    /// Slide to another workspace's page. `windows` come back to front, with a picture of each. One without a target goes
    /// where it was last seen.
    func slide(_ trip: Glide.Trip, _ windows: [(Window, Picture)], to targets: Glide.Frames, speed: Double) -> Int {
        nextTurn()
        self.speed = speed
        renewed = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pages[current].workspace = trip.from
        pages[current].windows = trip.leaving
        if let page = page(of: trip) {
            current = page
        } else {
            var place = pages[current].place
            if let old = pages.firstIndex(where: { $0.workspace == trip.to }) {   // its windows have changed
                place = pages[old].place
                pages[old].layer.removeFromSuperlayer()
                pages.remove(at: old)
                if old < current { current -= 1 }
            } else {
                repeat { place += trip.forward ? 1 : -1 } while pages.contains { $0.place == place }
            }
            var page = Page(place: place, workspace: trip.to, windows: Set(trip.coming))
            page.layer.position.x = CGFloat(place) * stride
            strip.addSublayer(page.layer)
            for (window, picture) in windows {
                let layer = CALayer()
                layer.anchorPoint = .zero
                guard let frame = targets[window.id] ?? spot(of: window) else { continue }   // shows once the pictures go
                layer.frame = local(frame)
                if trip.tiles.contains(window.id) {
                    layer.masksToBounds = true
                    let size = picture.size(scale)
                    page.items[window.id] = Item(frame: layer, pictured: size)
                    show(picture, size: size, in: layer)
                } else {
                    fill(layer, picture)
                }
                page.layer.addSublayer(layer)
            }
            if let id = trip.carried, let item = pages[current].items.removeValue(forKey: id) {
                // It changes pages without moving on screen, and then goes to its new place while the pages move.
                for layer in [item.frame] + item.riders {
                    layer.position.x += CGFloat(pages[current].place - place) * stride
                    page.layer.addSublayer(layer)
                }
                page.items[id] = item
                page.windows.insert(id)
                if let target = targets[id] { send(item, to: local(target)) }
            } else if let border = Stage.border, let focus = trip.focus, let item = page.items[focus] {
                let layer = CALayer()
                layer.anchorPoint = .zero
                layer.frame = item.frame.frame.insetBy(dx: -border.reach, dy: -border.reach)
                fill(layer, border.picture)
                layer.contentsCenter = CGRect(x: 0.5, y: 0.5, width: 0.01 / layer.frame.width, height: 0.01 / layer.frame.height)
                page.layer.addSublayer(layer)
                page.items[focus]?.riders.append(layer)
            }
            pages.append(page)
            current = pages.count - 1
        }
        move(strip, to: CGRect(origin: CGPoint(x: -CGFloat(pages[current].place) * stride, y: 0), size: strip.frame.size), speed)
        CATransaction.commit()
        CATransaction.flush()
        return turn
    }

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

    /// `front` goes over the others.
    func glide(to targets: Glide.Frames, speed: Double, keepingTurn: Bool = false, front: CGWindowID? = nil) -> Int {
        // Closing a window holds the pictures still until it is gone.
        if turn == 0 { renewed = CACurrentMediaTime() }
        if !keepingTurn { nextTurn() }
        self.speed = speed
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
            if id == front { for layer in [item.frame] + item.riders { layer.zPosition = 1 } }
            send(item, to: target)
        }
        CATransaction.commit()
        CATransaction.flush()
        return turn
    }

    /// Glide one window's pictures, and its border.
    private func send(_ item: Item, to target: CGRect) {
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

    private var speed = 1.0
    var renewed = CACurrentMediaTime()

    /// Seconds since the pictures were last taken.
    var age: Double { CACurrentMediaTime() - renewed }

    /// A window's look at its new size, blended in over the older picture.
    func renew(_ id: CGWindowID, _ picture: Picture) {
        guard let item = items[id] else { return }
        // The window may have changed size again since anyone asked, so only the picture knows how large it was.
        let size = picture.size(scale)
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
    private func show(_ picture: Picture, size: CGSize, in frame: CALayer) -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        fill(layer, picture)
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

    private func fill(_ layer: CALayer, _ picture: Picture) {
        layer.contents = picture.image
        layer.contentsRect = picture.share
        layer.contentsScale = scale
    }

    /// Glide a layer to a new frame. Each move adds only the distance it changes, so a second one while the first still
    /// runs bends the path instead of stopping it.
    private func move(_ layer: CALayer, to frame: CGRect, _ speed: Double) {
        let old = layer.frame
        guard old != frame else { return }
        layer.frame = frame
        func animate(_ path: String, from: NSValue, to: NSValue) {
            let spring = CASpringAnimation(keyPath: path)
            // Critically damped, so it never overshoots, and pushed off, so the first frame already shows it move: 13% of
            // the way, where a start from rest shows 3%. It has 0.1% left after `Glide.length`.
            let rate = 2 * Double.pi / (0.2 / speed)
            spring.stiffness = rate * rate
            spring.damping = 2 * rate
            spring.initialVelocity = rate / 2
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
