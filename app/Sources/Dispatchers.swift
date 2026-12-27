import AppKit

// Hyprland dispatchers, carried out on macOS through OmniWM: over its socket (`OmniSocket`), or its command line
// (`omniwmctl`) for what that doesn't cover.

enum Dispatchers {
    static let known: Set<String> = [
        "exec", "execr", "killactive", "closewindow", "togglefloating", "setfloating", "settiled",
        "fullscreen", "fullscreenstate", "movefocus", "movewindow", "swapwindow", "moveintogroup",
        "moveoutofgroup", "workspace", "movetoworkspace", "movetoworkspacesilent", "togglespecialworkspace",
        "togglesplit", "swapsplit", "layoutmsg", "resizeactive", "focusmonitor", "movecurrentworkspacetomonitor",
        "swapactiveworkspaces", "focuscurrentorlast", "focusurgentorlast", "cyclenext", "changegroupactive",
        "togglegroup", "pseudo", "pin", "centerwindow", "submap", "exit", "forcerendererreload", "dpms",
        // HyprMac additions
        "omniwm", "omniwmctl", "focusapp", "layout", "reload", "overview", "balance", "sendshortcut",
        "readingmode", "recordmode", "prompter", "reserve",
    ]

    /// Shows a short message: a pill on screen in the agent, a printed line in the CLI.
    static var notify: ((String) -> Void)?

    static let omniQueue = DispatchQueue(label: "hyprmac.omniwm", qos: .userInteractive)

    static var omniwmctlPath: String? = {
        for p in ["/opt/homebrew/bin/omniwmctl", "/usr/local/bin/omniwmctl",
                  "/Applications/OmniWM.app/Contents/MacOS/omniwmctl",
                  "/Applications/OmniWM.app/Contents/Resources/omniwmctl"] {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }()

    static let shellPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        let base = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var seen = Set<String>()
        return (extra + base.split(separator: ":").map(String.init)).filter { seen.insert($0).inserted }.joined(separator: ":")
    }()

    struct Result {
        var status: Int32
        var output: String
        var ok: Bool { status == 0 }
    }

    /// One omniwmctl process, built but maybe not yet started.
    private struct Launch {
        let args: [String]
        let process: Process?
        let pipe = Pipe()
        let exited = DispatchSemaphore(value: 0)
    }

    private static func makeLaunch(_ args: [String]) -> Launch {
        guard let path = omniwmctlPath else { return Launch(args: args, process: nil) }
        let l = Launch(args: args, process: Process())
        let p = l.process!
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = l.pipe
        p.standardError = l.pipe
        p.standardInput = FileHandle.nullDevice
        // Not `waitUntilExit()`: it polls the run loop and added ~65 ms to every call (omniwmctl itself takes ~8 ms).
        let exited = l.exited
        p.terminationHandler = { _ in exited.signal() }
        return l
    }

    /// Start the process, then wait for it and read what it printed.
    private static func collect(_ l: Launch, started: Bool, quiet: Bool) -> Result {
        guard let p = l.process else {
            Log.write("omniwmctl not found; is OmniWM installed?")
            return Result(status: 127, output: "omniwmctl not found")
        }
        guard started else { return Result(status: 126, output: "could not start omniwmctl") }
        let data = l.pipe.fileHandleForReading.readDataToEndOfFile()
        l.exited.wait()
        let result = Result(status: p.terminationStatus, output: String(data: data, encoding: .utf8) ?? "")
        logFailure(l.args, result, quiet: quiet)
        return result
    }

    private static func logFailure(_ args: [String], _ r: Result, quiet: Bool) {
        // "ignored: no_change" (e.g. switching to the workspace you are on) is not a failure worth logging.
        guard !r.ok, !quiet, !r.output.contains("ignored") else { return }
        Log.write("omniwmctl \(args.joined(separator: " ")) -> \(r.status): \(r.output.prefix(300))")
    }

    /// Ask OmniWM for what `omniwmctl` does with these arguments, and wait for its answer (call from omniQueue or a CLI
    /// context).
    @discardableResult
    static func omniwmctl(_ args: [String], quiet: Bool = false) -> Result {
        omniwmctlTogether([args], quiet: quiet)[0]
    }

    /// Several calls at the same time, results in order. Over the socket they arrive in one write. The ones left to
    /// omniwmctl are built first and started back to back, so they reach OmniWM within about a millisecond of each other;
    /// with `inOrder`, each of those waits for the one before it instead.
    @discardableResult
    static func omniwmctlTogether(_ calls: [[String]], quiet: Bool = false, inOrder: Bool = false) -> [Result] {
        var results = OmniSocket.send(calls)
        for (args, r) in zip(calls, results) { if let r { logFailure(args, r, quiet: quiet) } }
        let left = calls.indices.filter { results[$0] == nil }
        for batch in inOrder ? left.map({ [$0] }) : [left] {
            for (i, r) in zip(batch, startOmniwmctl(batch.map { calls[$0] }, quiet: quiet)) { results[i] = r }
        }
        return results.map { $0! }
    }

    private static func startOmniwmctl(_ calls: [[String]], quiet: Bool) -> [Result] {
        let launches = calls.map(makeLaunch)
        let started = launches.map { l -> Bool in
            guard let p = l.process else { return false }
            do { try p.run(); return true } catch { Log.write("omniwmctl \(l.args.joined(separator: " ")): \(error)"); return false }
        }
        return zip(launches, started).map { collect($0, started: $1, quiet: quiet) }
    }

    /// Try each command in turn until one succeeds; used where Dwindle and the scrolling layout differ.
    /// True when one of them was carried out.
    @discardableResult
    static func omniCommand(_ alternatives: [String]...) -> Bool {
        for args in alternatives {
            let r = omniwmctl(["command"] + args)
            if r.ok { return true }
            // Only fall through on a layout mismatch or unsupported command; a real failure stops here.
            if !(r.output.contains("layout_mismatch") || r.output.contains("unsupported") || r.output.contains("invalid")) { return false }
        }
        return false
    }

    static func exec(_ command: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = shellPath
        p.environment = env
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        p.standardInput = FileHandle.nullDevice
        let log = Log.handle()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice
        do {
            try p.run()
            DispatchQueue.global(qos: .utility).async { p.waitUntilExit() }
        } catch {
            Log.write("exec failed: \(command): \(error)")
        }
    }

    static func direction(_ arg: String) -> String? {
        switch arg.trimmingCharacters(in: .whitespaces).lowercased() {
        case "l", "left": return "left"
        case "r", "right": return "right"
        case "u", "t", "up", "top": return "up"
        case "d", "b", "down", "bottom": return "down"
        default: return nil
        }
    }

    static func scratchSlot(_ name: String) -> String {
        // special, special:magic -> 1; special:2 -> 2; any other name hashes to a stable slot 1-10.
        var n = name.lowercased()
        if n.hasPrefix("special") { n = String(n.dropFirst(7)) }
        if n.hasPrefix(":") { n = String(n.dropFirst()) }
        if n.isEmpty || n == "magic" || n == "scratchpad" { return "1" }
        if let i = Int(n), (1...10).contains(i) { return String(i) }
        let sum = n.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return String(sum % 10 + 1)
    }

    /// Carry out one dispatcher. `submapHandler` is set by the daemon; the CLI has none.
    static func run(_ dispatcher: String, _ rawArg: String, sync: Bool = false, submapHandler: ((String) -> Void)? = nil, reload: (() -> Void)? = nil) {
        let arg = rawArg.trimmingCharacters(in: .whitespaces)
        switch dispatcher {
        case "exec", "execr":
            // Hyprland exec rules look like `[float] cmd`; drop the rule block.
            var cmd = arg
            if cmd.hasPrefix("["), let close = cmd.firstIndex(of: "]") { cmd = String(cmd[cmd.index(after: close)...]).trimmingCharacters(in: .whitespaces) }
            // Off the caller's thread (the key tap's): starting a process takes a millisecond or two, and
            // running in order with the omniwmctl dispatchers keeps presses in the order they were made.
            if sync { exec(cmd) } else { omniQueue.async { exec(cmd) } }
        case "submap":
            submapHandler?(arg.lowercased() == "reset" ? "" : arg)
        case "reload":
            reload?()
        default:
            if sync { omniQueue.sync { runOmni(dispatcher, arg) } }
            else { omniQueue.async { runOmni(dispatcher, arg) } }
        }
    }

    /// These leave the windows on screen where they are, or glide them to their new places themselves (`rearrange`).
    /// Anything else may show other windows, so it takes the last move's pictures away first.
    private static let keepsPictures: Set<String> = [
        "movefocus", "movewindow", "swapwindow", "togglesplit", "swapsplit", "layoutmsg", "resizeactive", "balance",
        "killactive", "closewindow", "movetoworkspacesilent", "exec", "execr", "sendshortcut",
    ]

    private static func runOmni(_ dispatcher: String, _ arg: String) {
        if !keepsPictures.contains(dispatcher) || arg.lowercased().hasPrefix("mon:") { Glide.uncover() }
        switch dispatcher {
        case "killactive", "closewindow":
            let closing = focusedWindowID()
            let shown = Glide.ready ? Glide.windowsOnScreen() : []
            rearrange([["close-focused-window"]], done: { gone(closing, before: shown) })
            refocusAfterClose(closing)
        case "togglefloating", "setfloating", "settiled":
            ReadingWindows.forgetFocused()
            omniCommand(["toggle-focused-window-floating"])
        case "fullscreen", "fullscreenstate":
            if arg == "native" || arg == "2" { omniCommand(["toggle-native-fullscreen"]) }
            else { omniCommand(["toggle-fullscreen"]) }
        case "movefocus":
            guard let d = direction(arg) else { return Log.write("movefocus: bad direction '\(arg)'") }
            omniCommand(["focus", d])
        case "movewindow", "swapwindow":
            if arg.lowercased().hasPrefix("mon:") {
                if let d = direction(String(arg.dropFirst(4))) { omniCommand(["move-to-monitor", d]) }
                return
            }
            guard let d = direction(arg) else { return Log.write("\(dispatcher): bad direction '\(arg)'") }
            if let ws = readWorkspace(), ws.layout == "dwindle" {
                moveDwindleWindow(d, read: ws)
            } else if d == "up" || d == "down" {
                omniCommand(["move-column", d], ["move-window-\(d)"])
            } else {
                omniCommand(["move-column", d], ["move", d])
            }
        case "moveintogroup", "moveoutofgroup":
            guard let d = direction(arg.isEmpty ? "r" : arg) else { return }
            omniCommand(["move", d])
        case "workspace":
            workspace(arg)
        case "movetoworkspace", "movetoworkspacesilent":
            let follow = dispatcher == "movetoworkspace"
            let target = arg.split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? arg
            // Reading-mode windows on the two workspaces a move touches are tiled or floated back by HyprMac's OmniWM
            // module as the move happens (`ReadingWindows`). A window sent to a scratchpad leaves reading mode.
            if target.lowercased().hasPrefix("special") {
                ReadingWindows.forgetFocused()
                omniCommand(["scratchpad", "assign", scratchSlot(target)])
            } else if let n = Int(target) {
                moveFocused(to: String(n), follow: follow)
            } else if ["+1", "e+1", "r+1", "m+1"].contains(target) {
                moveFocused(to: "down", follow: follow)
            } else if ["-1", "e-1", "r-1", "m-1"].contains(target) {
                moveFocused(to: "up", follow: follow)
            } else {
                Log.write("\(dispatcher): unsupported target '\(target)'")
            }
        case "togglespecialworkspace":
            omniCommand(["scratchpad", "toggle", scratchSlot(arg)])
        case "togglesplit":
            rearrange([["toggle-split"]])
        case "swapsplit":
            rearrange([["swap-split"]])
        case "layoutmsg":
            let words = arg.split(separator: " ").map { String($0).lowercased() }
            switch words.first ?? "" {
            case "togglesplit": rearrange([["toggle-split"]])
            case "swapsplit": rearrange([["swap-split"]])
            case "preselect":
                if words.count > 1, let d = direction(words[1]) { omniCommand(["preselect", d]) }
                else { omniCommand(["preselect", "clear"]) }
            case "movetoroot", "move-to-root": rearrange([["move-to-root"]])
            default: Log.write("layoutmsg: unsupported '\(arg)'")
            }
        case "resizeactive":
            resize(arg)
        case "focusmonitor":
            switch arg.lowercased() {
            case "-1", "l", "left", "u", "up", "prev", "previous": omniCommand(["focus-monitor", "prev"])
            case "last": omniCommand(["focus-monitor", "last"])
            default: omniCommand(["focus-monitor", "next"])
            }
        case "movecurrentworkspacetomonitor", "swapactiveworkspaces":
            let d = direction(arg) ?? (arg.contains("-") ? "left" : "right")
            omniCommand(["swap-workspace-with-monitor", d])
        case "focuscurrentorlast", "focusurgentorlast", "cyclenext":
            omniCommand(["focus", "previous"])
        case "changegroupactive":
            if arg.lowercased().hasPrefix("b") { omniCommand(["focus-window", "up-or-bottom"]) }
            else { omniCommand(["focus-window", "down-or-top"]) }
        case "centerwindow":
            omniCommand(["center-column"])
        case "dpms":
            if arg.lowercased().hasPrefix("off") { exec("pmset displaysleepnow") }
        case "togglegroup", "pseudo", "pin", "exit", "forcerendererreload":
            Log.write("\(dispatcher) has no macOS equivalent; ignored")
        case "omniwm":
            let words = arg.split(separator: " ").map(String.init)
            if !words.isEmpty { omniwmctl(["command"] + words) }
        case "omniwmctl":
            let words = arg.split(separator: " ").map(String.init)
            if !words.isEmpty { omniwmctl(words) }
        case "layout":
            switch arg.lowercased() {
            case "dwindle", "tiling": omniCommand(["set-workspace-layout", "dwindle"])
            case "scrolling", "niri", "scroller": omniCommand(["set-workspace-layout", "niri"])
            default: omniCommand(["toggle-workspace-layout"])
            }
        case "overview":
            omniCommand(["toggle-overview"])
        case "balance":
            rearrange([["balance-sizes"]])
        case "focusapp":
            focusApp(arg)
        case "sendshortcut":
            sendShortcut(arg)
        case "readingmode":
            Modes.readingMode(arg)
        case "recordmode":
            Modes.recordMode(arg, config: { HyprConfig.load(path: Paths.config) })
        case "prompter":
            Modes.prompter(arg)
        case "reserve":
            Modes.reserve(arg, config: { HyprConfig.load(path: Paths.config) })
        default:
            Log.write("unknown dispatcher \(dispatcher)")
        }
    }

    // MARK: movewindow on a dwindle workspace

    /// One tiled window as `omniwmctl query windows` reports it (Cocoa coordinates: larger y is higher).
    private struct Tile {
        var id: String
        /// From the Dwindle tree (`DwindleTree.frames`); live, so mid-flight while the window animates, when there is no tree.
        var frame: CGRect
        var focused: Bool
        var fullscreen: Bool
        /// macOS's number for the window.
        var window: CGWindowID
    }

    /// The focused workspace as OmniWM reports it right now.
    private struct WorkspaceRead {
        var id: String
        var layout: String
        var tiles: [Tile]
        /// The frames come from the Dwindle tree, not from windows that may be moving.
        var settled = false

        /// Each window's part of the workspace, for `Glide`. A fullscreen window has none.
        var slots: Glide.Frames? {
            guard settled, !tiles.contains(where: { $0.fullscreen || $0.window == 0 }) else { return nil }
            let side = DwindleTree.side
            return Dictionary(tiles.map { t in
                (t.window, CGRect(x: t.frame.minX / side, y: 1 - t.frame.maxY / side, width: t.frame.width / side, height: t.frame.height / side))
            }, uniquingKeysWith: { a, _ in a })
        }
    }

    private static func payload(_ r: Result) -> [String: Any]? {
        guard r.ok, let data = r.output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let payload = result["payload"] as? [String: Any] else { return nil }
        return payload
    }

    private static func tiles(from list: [[String: Any]]) -> [Tile] {
        list.compactMap { w in
            guard w["mode"] as? String == "tiling", let id = w["id"] as? String,
                  let f = w["frame"] as? [String: Any],
                  let x = (f["x"] as? NSNumber)?.doubleValue, let y = (f["y"] as? NSNumber)?.doubleValue,
                  let width = (f["width"] as? NSNumber)?.doubleValue, let height = (f["height"] as? NSNumber)?.doubleValue
            else { return nil }
            return Tile(id: id, frame: CGRect(x: x, y: y, width: width, height: height), focused: w["isFocused"] as? Bool ?? false,
                        fullscreen: w["isFullscreen"] as? Bool ?? false, window: (w["windowId"] as? NSNumber)?.uint32Value ?? 0)
        }
    }

    /// OmniWM gave no usable tree: it isn't asked for one again before this.
    private static var noTreeUntil = Date.distantPast
    /// When our last move went out. OmniWM animates for 200 ms, so live frames are final 250 ms after it.
    private static var lastMove = Date.distantPast

    /// A workspace's layout and tiles: the focused one's, or those of `id`. The queries run at the same time: one round
    /// trip, not three. `windows --visible` covers every visible workspace (one per screen).
    /// With `commands`, OmniWM carries those out first, in the same write: it answers with the new layout in about 1 ms
    /// that way, and in up to 40 ms when asked a moment later, while it moves the windows. nil if it refused one.
    private static func readWorkspace(_ id: String? = nil, after commands: [[String]] = [], retries: Int = 20) -> WorkspaceRead? {
        let fields = ["--fields", "id,window-id,workspace,frame,mode,is-focused,is-fullscreen"]
        let answers = omniwmctlTogether(commands.map { ["command"] + $0 }
                                        + [["query", "workspaces", "--visible", "--format", "json"],
                                           ["query", "windows", "--visible"] + fields + ["--format", "json"]]
                                        + (Date() < noTreeUntil ? [] : [["query", "dwindle-tree", "--format", "json"]]),
                                        quiet: commands.isEmpty, inOrder: !commands.isEmpty)
        guard answers.prefix(commands.count).allSatisfy(\.ok) else { return nil }
        let r = Array(answers.dropFirst(commands.count))
        // For a moment after a window leaves, OmniWM calls no workspace focused.
        guard let spaces = payload(r[0])?["workspaces"] as? [[String: Any]],
              let ws = spaces.first(where: { id != nil ? $0["id"] as? String == id : $0["isFocused"] as? Bool == true }),
              let wsID = ws["id"] as? String, let layout = ws["layout"] as? String,
              let windows = payload(r[1])?["windows"] as? [[String: Any]] else { return nil }
        var tiles = tiles(from: windows.filter { ($0["workspace"] as? [String: Any])?["id"] as? String == wsID })
        guard layout == "dwindle", !tiles.isEmpty else { return WorkspaceRead(id: wsID, layout: layout, tiles: tiles, settled: layout == "dwindle") }
        if r.count > 2 {
            let answer = payload(r[2])
            // OmniWM answers for the screen it takes commands on; that can be another one than the focused window's.
            let sameScreen = ((answer?["workspace"] as? [String: Any])?["id"] as? String ?? wsID) == wsID
            if sameScreen, let nodes = (answer?["tree"] as? [String: Any])?["nodes"] as? [[String: Any]],
               let frames = DwindleTree.frames(nodes: nodes, visible: Set(tiles.map(\.id))) {
                for i in tiles.indices { tiles[i].frame = frames[tiles[i].id]! }
                return WorkspaceRead(id: wsID, layout: layout, tiles: tiles, settled: true)
            }
            if sameScreen, r[2].ok, retries > 0 {
                // A window just opened or closed: OmniWM has no tree, or an older one, until it has laid the workspace out.
                usleep(10_000)
                return readWorkspace(id, retries: retries - 1)
            }
            if sameScreen { noTreeUntil = Date(timeIntervalSinceNow: 60) }
        }
        // The live frames have to do, once the last move's animation is over.
        let moving = lastMove.timeIntervalSinceNow + 0.25
        if moving > 0 {
            Thread.sleep(forTimeInterval: moving)
            return readWorkspace(id, retries: 0)
        }
        return WorkspaceRead(id: wsID, layout: layout, tiles: tiles)
    }

    /// Send OmniWM commands that rearrange the focused workspace's tiles. With pictures on (`Glide`), pictures of the
    /// windows glide to where OmniWM's tree says they belong afterwards; without, OmniWM's own animation shows.
    /// `done` waits for a change that takes a while, and says whether it came. `plain` sends other commands when there
    /// are no pictures.
    private static func rearrange(from before: WorkspaceRead? = nil, _ commands: [[String]], done: (() -> Bool)? = nil, plain: (() -> Void)? = nil) {
        func send() { omniwmctlTogether(commands.map { ["command"] + $0 }) }
        guard Glide.ready, let read = before ?? readWorkspace(), let slots = read.slots else {
            Glide.uncover()
            return (plain ?? send)()
        }
        Glide.run(slots, plain: plain ?? send) {
            let after = readWorkspace(read.id, after: commands)
            guard let done else { return after?.slots }
            return after != nil && done() ? readWorkspace(read.id)?.slots : nil
        }
    }

    /// Whether the window has left OmniWM's list. Closing takes most apps about 170 ms; one that takes longer than this
    /// may be asking first, and one that shows a window that wasn't there `before` the close is.
    private static func gone(_ window: String?, before shown: Set<CGWindowID>) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < 0.35, Glide.windowsOnScreen().isSubset(of: shown) {
            let r = omniwmctl(["query", "windows", "--visible", "--fields", "id", "--format", "json"], quiet: true)
            guard let windows = payload(r)?["windows"] as? [[String: Any]] else { return false }
            if !windows.contains(where: { $0["id"] as? String == window }) { return true }
            usleep(4_000)
        }
        return false
    }

    /// AeroSpace-style `move` for Dwindle, decided from its tree, so without waiting for the last move's
    /// animation. If a tile is next to the window in that direction, `move-column` swaps with it. If not,
    /// and the window's partner sits across the other axis (two windows side by side and J pressed), flip
    /// the split so the window lands below/above/left/right of the partner, plus `swap-split` when it would
    /// land on the wrong side. A window already at the edge of its row stays put.
    /// (`move` can't be used here: in Dwindle it joins the neighbor's tab group instead of swapping.)
    private static func moveDwindleWindow(_ d: String, read: WorkspaceRead) {
        defer { lastMove = Date() }
        guard let focus = read.tiles.first(where: { $0.focused }) else {
            omniCommand(["move-column", d])
            return
        }
        guard !focus.fullscreen else { return }   // it fills the workspace: no tile is next to it
        let f = focus.frame
        let others = read.tiles.filter { !$0.focused }
        let tol: CGFloat = 8
        let horizontal = d == "left" || d == "right"

        func overlap(_ a: ClosedRange<CGFloat>, _ b: ClosedRange<CGFloat>) -> Bool { min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound) > tol }
        // Cocoa coordinates: up is a larger y.
        let neighbors = others.filter { t in
            switch d {
            case "right": return t.frame.minX >= f.maxX - tol && overlap(t.frame.minY...t.frame.maxY, f.minY...f.maxY)
            case "left": return t.frame.maxX <= f.minX + tol && overlap(t.frame.minY...t.frame.maxY, f.minY...f.maxY)
            case "up": return t.frame.minY >= f.maxY - tol && overlap(t.frame.minX...t.frame.maxX, f.minX...f.maxX)
            default: return t.frame.maxY <= f.minY + tol && overlap(t.frame.minX...t.frame.maxX, f.minX...f.maxX)
            }
        }
        if !neighbors.isEmpty {
            rearrange(from: read, [["move-column", d]])
            return
        }

        // No tile that way. The partner to flip against shares the window's extent across the move axis.
        let partner = others.filter { t in
            horizontal
                ? abs(t.frame.minX - f.minX) <= tol && abs(t.frame.width - f.width) <= tol
                : abs(t.frame.minY - f.minY) <= tol && abs(t.frame.height - f.height) <= tol
        }.min { a, b in
            hypot(a.frame.midX - f.midX, a.frame.midY - f.midY) < hypot(b.frame.midX - f.midX, b.frame.midY - f.midY)
        }
        guard let p = partner else { return }

        // toggle-split keeps child order: the first child is the left / lower tile, the second the right / upper
        // one (Cocoa coordinates). So the window ends up left or lower if it is first now, right or upper if second.
        let isFirst = horizontal ? f.midY < p.frame.midY : f.midX < p.frame.midX
        let wantFirst = d == "left" || d == "down"
        let needsSwap = isFirst != wantFirst
        // The two commands commute. Sent one after the other, OmniWM could start animating toward the half-done
        // layout and then turn round: the windows visibly hop the wrong way. Sent together, both are in before a
        // frame is drawn.
        rearrange(from: read, [["toggle-split"]] + (needsSwap ? [["swap-split"]] : []))
    }

    private static func workspace(_ arg: String) {
        let a = arg.lowercased()
        if let n = Int(a) {
            omniCommand(["switch-workspace", String(n)])
        } else if ["+1", "e+1", "r+1", "m+1"].contains(a) {
            omniCommand(["switch-workspace", "next"])
        } else if ["-1", "e-1", "r-1", "m-1"].contains(a) {
            omniCommand(["switch-workspace", "prev"])
        } else if a == "previous" || a == "previous_per_monitor" {
            omniCommand(["switch-workspace", "back-and-forth"])
        } else if a.hasPrefix("special") {
            omniCommand(["scratchpad", "toggle", scratchSlot(a)])
        } else if a.hasPrefix("name:") {
            omniwmctl(["workspace", "focus-name", String(arg.dropFirst(5))])
        } else {
            omniwmctl(["workspace", "focus-name", arg])
        }
    }

    private static func resize(_ arg: String) {
        let nums = arg.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0.replacingOccurrences(of: "%", with: "")) }
        guard nums.count >= 2 else { Log.write("resizeactive needs 'X Y'"); return }
        // Dwindle's command for each direction, and the scrolling layout's.
        let axes = [(nums[0], "horizontal", "set-container-primary-span"), (nums[1], "vertical", "set-window-secondary-span")].filter { $0.0 != 0 }
        let steps = axes.map { size, axis, span in (dwindle: ["resize", axis, size > 0 ? "grow" : "shrink"], scrolling: [span, size > 0 ? "+10%" : "-10%"]) }
        rearrange(steps.map(\.dwindle), plain: { for step in steps { omniCommand(step.dwindle, step.scrolling) } })
    }

    /// Move the focused window to a workspace; with `follow`, go there with that window still focused,
    /// as Hyprland's movetoworkspace does (switching alone would focus the workspace's last window).
    /// While any window is in reading mode, HyprMac's OmniWM module does the following, after it has tiled or floated
    /// back the windows the move touched, so the workspace shows once, already laid out.
    private static func moveFocused(to workspace: String, follow: Bool) {
        if follow, ReadingWindows.handFollowToModule() {
            if !omniCommand(["move-to-workspace", workspace]) { ReadingWindows.dropFollow() }
            return
        }
        guard follow else { return rearrange([["move-to-workspace", workspace]]) }
        let show = focusedWindowID().map { ["window", "navigate", $0] }
            ?? ["command", "switch-workspace", Int(workspace) != nil ? workspace : workspace == "down" ? "next" : "prev"]
        // Both in one write. For about 10 ms after a move OmniWM is still focusing the window left behind, and a
        // navigate that arrives then is undone or leaves nothing focused.
        omniwmctlTogether([["command", "move-to-workspace", workspace], show], inOrder: true)
    }

    /// When the closed window was its app's last (Finder, say), macOS leaves that app active with nothing
    /// focused. Hyprland moves focus to the next window on the workspace; do the same.
    private static func refocusAfterClose(_ closing: String?) {
        let start = Date()
        while Date().timeIntervalSince(start) < 0.6 {   // by the clock: with OmniWM hung, each look takes 5 s
            usleep(20_000)
            switch focusedWindowID() {
            case nil: continue
            // OmniWM goes on naming the closed window for about 150 ms, and the next key would act on it. One that stays
            // longer is still open (asking to save, say).
            case closing where Date().timeIntervalSince(start) < 0.3: continue
            default: return
            }
        }
        let ws = omniwmctl(["query", "workspaces", "--current", "--fields", "id", "--format", "json"])
        guard let wsData = ws.output.data(using: .utf8),
              let wsJSON = try? JSONSerialization.jsonObject(with: wsData) as? [String: Any],
              let payload = (wsJSON["result"] as? [String: Any])?["payload"] as? [String: Any],
              let wsID = (payload["workspaces"] as? [[String: Any]])?.first?["id"] as? String else { return }
        let r = omniwmctl(["query", "windows", "--workspace", wsID, "--fields", "id,focus-rank", "--format", "json"])
        guard r.ok, let data = r.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return }
        var found: [(String, Int)] = []
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                if let id = d["id"] as? String, id.hasPrefix("ow_") { found.append((id, d["focusRank"] as? Int ?? Int.max)) }
                d.values.forEach(walk)
            } else if let a = v as? [Any] { a.forEach(walk) }
        }
        walk(json)
        if let next = found.min(by: { $0.1 < $1.1 })?.0 { omniwmctl(["window", "focus", next]) }
    }

    private static func focusedWindowID() -> String? {
        let r = omniwmctl(["query", "windows", "--focused", "--fields", "id", "--format", "json"])
        guard r.ok, let data = r.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func find(_ v: Any) -> String? {
            if let d = v as? [String: Any] {
                if let id = d["id"] as? String, id.hasPrefix("ow_") { return id }
                for x in d.values { if let f = find(x) { return f } }
            } else if let a = v as? [Any] { for x in a { if let f = find(x) { return f } } }
            return nil
        }
        return find(json)
    }

    /// Focus the most recent window of an app (bundle id or app name), launching it when it has none.
    private static func focusApp(_ target: String) {
        guard !target.isEmpty else { return }
        let isBundle = target.contains(".") && !target.contains(" ")
        func newestWindow() -> String? {
            let selector = isBundle ? ["--bundle-id", target] : ["--app", target]
            let r = omniwmctl(["query", "windows"] + selector + ["--fields", "id,focus-rank", "--format", "json"])
            guard r.ok, let data = r.output.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
            var found: [(String, Int)] = []
            func walk(_ v: Any) {
                if let d = v as? [String: Any] {
                    if let id = d["id"] as? String, id.hasPrefix("ow_") {
                        found.append((id, d["focusRank"] as? Int ?? Int.max))
                    }
                    d.values.forEach(walk)
                } else if let a = v as? [Any] { a.forEach(walk) }
            }
            walk(json)
            return found.min(by: { $0.1 < $1.1 })?.0
        }
        if let id = newestWindow() {
            omniwmctl(["window", "navigate", id])
            return
        }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = isBundle ? ["-b", target] : ["-a", target]
        try? open.run()
        open.waitUntilExit()
        for _ in 0..<40 {
            usleep(100_000)
            if let id = newestWindow() { omniwmctl(["window", "navigate", id]); return }
        }
    }

    private static func sendShortcut(_ arg: String) {
        // `sendshortcut, MODS, key` — post a key chord to the focused app.
        let parts = arg.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let mods = Mods.parse(parts[0]), case .code(let code)? = Keys.parse(parts[1]) else {
            return Log.write("sendshortcut needs 'MODS, key'")
        }
        let flags = mods.resolve(superIs: Settings.superIs).cgFlags
        DispatchQueue.main.async {
            let src = CGEventSource(stateID: .privateState)
            for down in [true, false] {
                if let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) {
                    e.flags = flags
                    e.setIntegerValueField(.eventSourceUserData, value: KeyTap.syntheticMarker)
                    e.post(tap: .cgSessionEventTap)
                }
            }
        }
    }
}
