import AppKit
import ApplicationServices

// Focus modes in the bar. HyprMac keeps the macOS menu bar invisible under OmniWM's bar, so the bar's `focus`
// widget draws its own Focus panel, like OmniWM's Bluetooth and battery panels: your modes with their icons,
// the one that is on, and a click to switch.
//
// Reading: macOS keeps the modes and the one that is on in ~/Library/DoNotDisturb/DB, which only apps with
// Full Disk Access can read. ModeConfigurations.json has each mode's name, symbol and color; Assertions.json
// gets a record the moment a Focus turns on and loses it when it turns off. HyprMac checks both files once a
// second and hands the result to the widget as JSON in the `hyprmac_focus` value.
//
// Switching: the Focus service only takes calls from Apple's apps, and Shortcuts' Set Focus action is the one
// way open to other apps. So HyprMac writes a "HyprMac Focus" shortcut that toggles whichever mode it is given
// (one If block per mode), signs it with the `shortcuts` command, and opens it for you to add, once. A click
// in the panel runs it with the mode's identifier. Any app can open the links, which only switch Focus or open
// Shortcuts and System Settings, so they carry no token.

enum Focus {
    static let shortcutName = "HyprMac Focus"

    struct Mode: Equatable {
        let id, name, symbol, tint: String
        let created: Double
    }

    /// The shortcut HyprMac last saw you add, and the modes it switches. A new mode needs a new shortcut.
    private struct Installed: Codable, Equatable {
        let id: String
        let modes: [String]
    }

    /// A switch that has been clicked but that Assertions.json doesn't show yet: the widget shows it at once.
    private struct Pending {
        let mode: String?
        var deadline: Date
    }

    /// A shortcut opened for you to add: the first new "HyprMac Focus" in your list is it.
    private struct Offer {
        let modes: [String]
        let before: Set<String>
        let deadline: Date
    }

    private static let db = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/DoNotDisturb/DB")
    private static let focusItem = "com.apple.menuextra.focusmode"
    private static let alwaysShow = 18      // Control Center's FocusModes value for "Always Show"
    private static let installedKey = "focusShortcut"

    // All state below is read and written on `queue` only.
    private static let queue = DispatchQueue(label: "hyprmac.focus")
    private static let runner = DispatchQueue(label: "hyprmac.focus.shortcuts")
    private static var modes: [Mode] = []
    private static var modesStamp: Date?
    private static var assertionsStamp: Date?
    private static var asserted: String?
    private static var lastOff = Date.distantPast
    private static var access = true
    private static var pending: Pending?
    private static var offer: Offer?
    private static var listed: [String: String]?   // identifier -> name, from `shortcuts list`
    private static var listedAt = Date.distantPast
    private static var listing = false
    private static var signing = false
    private static var problem = ""
    private static var sent: (json: String, omni: pid_t)?

    private static var installed: Installed? {
        get { UserDefaults.standard.data(forKey: installedKey).flatMap { try? JSONDecoder().decode(Installed.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: installedKey) }
    }

    // MARK: Links

    /// hyprmac://focus/toggle/<mode>, hyprmac://focus/setup, hyprmac://focus/access, hyprmac://focus/settings
    static func handle(_ url: URL) {
        guard url.scheme == "hyprmac", url.host == "focus" else { return }
        let parts = url.path.split(separator: "/").map(String.init)
        switch parts.first {
        case "toggle" where parts.count == 2:
            // Opening the link made HyprMac the active app; hand that back so focus stays where it was.
            Tray.afterSteppingBack { queue.async { toggle(parts[1]) } }
        case "setup":
            queue.async { setup() }
        case "access":
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        case "settings":
            open("x-apple.systempreferences:com.apple.Focus-Settings.extension")
        default:
            Log.write("focus: unknown link \(url.absoluteString)")
        }
    }

    private static func open(_ link: String) {
        guard let url = URL(string: link) else { return }
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }

    /// Queue. Runs the shortcut for one mode: on if it is off, off if it is on. Turning one on turns the other off.
    private static func toggle(_ id: String) {
        guard let mode = modes.first(where: { $0.id == id }) else {
            Log.write("focus: no mode \(id)")
            return
        }
        // No shortcut yet, or one written before this mode existed: add the shortcut first.
        guard need() != "shortcut", let installed, installed.modes.contains(id) else {
            setup()
            return
        }
        pending = Pending(mode: active() == id ? nil : id, deadline: Date().addingTimeInterval(30))
        publish()
        runner.async {
            let input = FileManager.default.temporaryDirectory.appendingPathComponent("hyprmac-focus-\(UUID().uuidString).txt")
            try? Data(id.utf8).write(to: input)
            let r = shortcuts(["run", installed.id, "-i", input.path], timeout: 20)
            try? FileManager.default.removeItem(at: input)
            queue.async {
                if r.ok {
                    Log.write("focus: switched \(mode.name)")
                    problem = ""
                    pending?.deadline = Date().addingTimeInterval(3)
                } else {
                    Log.write("focus: the shortcut didn't run: \(r.output.prefix(300))")
                    pending = nil
                    problem = "The HyprMac Focus shortcut didn't run. Open Shortcuts to check it, or add it again."
                    listedAt = .distantPast     // maybe it was deleted
                }
                refresh()
                publish()
            }
        }
    }

    /// Queue. Writes the shortcut for your current modes, signs it, and opens it in Shortcuts to add.
    private static func setup() {
        guard access else {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
            return
        }
        guard !modes.isEmpty, !signing else { return }
        let list = modes
        signing = true
        problem = ""
        publish()
        runner.async {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hyprmac-focus", isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir.appendingPathComponent("signed"), withIntermediateDirectories: true)
            // `shortcuts sign` reads only files named .shortcut.
            let raw = dir.appendingPathComponent("\(shortcutName).shortcut")
            let signed = dir.appendingPathComponent("signed/\(shortcutName).shortcut")
            let before = Set(listShortcuts().map { Array($0.keys) } ?? [])
            var r = (ok: false, output: "")
            do {
                try PropertyListSerialization.data(fromPropertyList: workflow(list), format: .binary, options: 0).write(to: raw)
                // "anyone" has Apple sign it. A "people-who-know-me" shortcut (signed on this Mac with your iCloud
                // account) can't be added while Shortcuts' Private Sharing is off, so it is only the fallback.
                r = shortcuts(["sign", "--mode", "anyone", "--input", raw.path, "--output", signed.path], timeout: 30)
                if !r.ok { r = shortcuts(["sign", "--mode", "people-who-know-me", "--input", raw.path, "--output", signed.path], timeout: 30) }
            } catch {
                r.output = "\(error)"
            }
            queue.async {
                signing = false
                guard r.ok else {
                    Log.write("focus: couldn't sign the shortcut: \(r.output.prefix(300))")
                    problem = "Shortcuts couldn't sign HyprMac's Focus shortcut. It needs you signed in to iCloud."
                    publish()
                    return
                }
                offer = Offer(modes: list.map(\.id), before: before, deadline: Date().addingTimeInterval(300))
                Log.write("focus: opened the shortcut for \(list.count) modes in Shortcuts")
                DispatchQueue.main.async { NSWorkspace.shared.open(signed) }
            }
        }
    }

    // MARK: State

    /// Main thread, once a second: read the Focus files and tell the widget what changed.
    static func update() {
        queue.async {
            refresh()
            checkShortcut()
            publish()
        }
    }

    /// Queue. Rereads the Focus files when their dates change, and every second while HyprMac can't read them:
    /// macOS lets an app without Full Disk Access see a file's date but not open it.
    private static func refresh() {
        func stamp(_ name: String) -> Date? {
            try? FileManager.default.attributesOfItem(atPath: db.appendingPathComponent(name).path)[.modificationDate] as? Date
        }
        let modesDate = stamp("ModeConfigurations.json"), assertionsDate = stamp("Assertions.json")
        var denied = false
        // A file that fails to read or parse (caught mid-write) keeps what was read before, and its date isn't
        // kept, so the next tick tries again.
        if !access || modesDate != modesStamp || modesDate == nil {
            switch read(db.appendingPathComponent("ModeConfigurations.json")) {
            case .record(let record):
                modesStamp = modesDate
                let read = modes(from: record)
                if read != modes {
                    modes = read
                    Log.write("focus: modes \(read.map(\.name).joined(separator: ", "))")
                }
            case .denied: denied = true
            case .unreadable: break
            }
        }
        if !denied, !access || assertionsDate != assertionsStamp || assertionsDate == nil {
            switch read(db.appendingPathComponent("Assertions.json")) {
            case .record(let record):
                assertionsStamp = assertionsDate
                readAssertions(record)
            case .denied: denied = true
            case .unreadable: break
            }
        }
        if denied {
            if access { Log.write("focus: no access to the Focus files; HyprMac needs Full Disk Access") }
            access = false
            // Forget what was read before, so the bar falls back to Apple's Focus item.
            (modes, asserted, modesStamp, assertionsStamp) = ([], nil, nil, nil)
            return
        }
        if !access { Log.write("focus: reading the Focus files") }
        access = true
        if let p = pending, p.mode == asserted || p.deadline < Date() { pending = nil }
    }

    enum Read {
        case record([String: Any])
        case denied         // no Full Disk Access
        case unreadable     // half written, or not the shape HyprMac knows
    }

    /// The first record of one of the Focus files. A missing file reads as an empty record.
    static func read(_ url: URL) -> Read {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let e as NSError {
            let posix = (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            if e.code == NSFileReadNoSuchFileError || posix == Int(ENOENT) { return .record([:]) }
            return e.code == NSFileReadNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES) ? .denied : .unreadable
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = root["data"] as? [[String: Any]] else { return .unreadable }
        return .record(records.first ?? [:])
    }

    /// The modes in ModeConfigurations.json's first record, oldest first (Do Not Disturb comes first).
    static func modes(from store: [String: Any]) -> [Mode] {
        let configs = store["modeConfigurations"] as? [String: [String: Any]] ?? [:]
        return configs.compactMap { id, config -> Mode? in
            guard let mode = config["mode"] as? [String: Any], let name = mode["name"] as? String else { return nil }
            let symbol = (mode["symbolImageName"] as? String).flatMap(publicSymbol) ?? "moon.fill"
            return Mode(id: id, name: name, symbol: symbol, tint: hex(mode["tintColorName"] as? String),
                        created: config["created"] as? Double ?? 0)
        }.sorted { ($0.created, $0.name) < ($1.created, $1.name) }
    }

    /// The symbol to draw for a mode's `symbolImageName`. Some of Apple's own modes use private symbols the bar
    /// can't draw (Work is `person.lanyardcard.fill`); their public look-alike without the person (`lanyardcard.fill`)
    /// keeps the mode recognizable instead of falling back to Do Not Disturb's moon.
    static func publicSymbol(_ name: String) -> String? {
        let candidates = [name] + (name.hasPrefix("person.") ? [String(name.dropFirst("person.".count))] : [])
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
    }

    private static func readAssertions(_ read: [String: Any]) {
        let mode = activeMode(in: read)
        if let ended = lastEnd(in: read) { lastOff = ended }
        if mode != asserted { Log.write("focus: \(mode ?? "off")") }
        asserted = mode
    }

    /// The mode of the newest Focus record in Assertions.json's first record. A Focus that ended leaves an
    /// invalidation record instead.
    static func activeMode(in store: [String: Any]) -> String? {
        let records = store["storeAssertionRecords"] as? [[String: Any]] ?? []
        let newest = records.max { ($0["assertionStartDateTimestamp"] as? Double ?? 0) < ($1["assertionStartDateTimestamp"] as? Double ?? 0) }
        return (newest?["assertionDetails"] as? [String: Any])?["assertionDetailsModeIdentifier"] as? String
    }

    /// When the last Focus ended.
    static func lastEnd(in store: [String: Any]) -> Date? {
        (store["storeInvalidationRecords"] as? [[String: Any]] ?? []).compactMap { $0["invalidationDateTimestamp"] as? Double }.max()
            .map { Date(timeIntervalSinceReferenceDate: $0) }
    }

    /// Queue. The mode that is on, as far as HyprMac knows.
    private static func active() -> String? {
        if let pending { return pending.mode }
        return asserted
    }

    /// Queue. Whether a Focus is on that the files don't name, such as one a schedule turned on: Apple's Focus
    /// item is in the menu bar then. It lingers about 6 seconds after a Focus ends, so a fresh end overrules it.
    private static func unnamedFocusOn() -> Bool {
        guard active() == nil, pending == nil, Date().timeIntervalSince(lastOff) > 10 else { return false }
        return appleItem(focusItem) != nil && !alwaysShown()
    }

    /// Queue. What the panel should ask you to do first, if anything.
    private static func need() -> String {
        guard access else { return "access" }
        guard let installed, listed.map({ $0[installed.id] != nil }) ?? true else { return "shortcut" }
        return Set(installed.modes) == Set(modes.map(\.id)) ? "" : "update"
    }

    private static func publish() {
        let omni = NSRunningApplication.runningApplications(withBundleIdentifier: "com.barut.OmniWM").first?.processIdentifier ?? 0
        guard omni != 0 else { return }
        let state: [String: Any] = [
            "modes": modes.map { ["id": $0.id, "name": $0.name, "symbol": $0.symbol, "tint": $0.tint] },
            "active": active() ?? "",
            "on": active() != nil || unnamedFocusOn(),
            "need": need(),
            "problem": problem,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8),
              sent.map({ $0.json != json || $0.omni != omni }) ?? true else { return }
        if Dispatchers.omniwmctl(["shell", "set", "hyprmac_focus", json], quiet: true).ok { sent = (json, omni) }
    }

    // MARK: The shortcut

    /// Queue. Lists your shortcuts now and then (every 2 seconds while one is waiting to be added) to see
    /// whether HyprMac's is there.
    private static func checkShortcut() {
        guard access, !listing else { return }
        let every: TimeInterval = offer != nil ? 2 : 60
        guard Date().timeIntervalSince(listedAt) >= every else { return }
        listing = true
        runner.async {
            let list = listShortcuts()
            queue.async {
                listing = false
                listedAt = Date()
                guard let list else { return }
                listed = list
                if let o = offer {
                    let ours = list.filter { !o.before.contains($0.key) && $0.value.hasPrefix(shortcutName) }
                    if let id = ours.keys.first {
                        installed = Installed(id: id, modes: o.modes)
                        offer = nil
                        problem = ""
                        Log.write("focus: the shortcut was added (\(list[id] ?? id))")
                    } else if o.deadline < Date() {
                        offer = nil
                    }
                }
                publish()
            }
        }
    }

    /// Runner. Your shortcuts by identifier, or nil if `shortcuts list` failed.
    private static func listShortcuts() -> [String: String]? {
        let r = shortcuts(["list", "--show-identifiers"], timeout: 10)
        return r.ok ? shortcutList(r.output) : nil
    }

    /// `shortcuts list --show-identifiers` output as identifier -> name. Each line is "Name (IDENTIFIER)".
    static func shortcutList(_ output: String) -> [String: String] {
        var list: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard line.hasSuffix(")"), let open = line.lastIndex(of: "(") else { continue }
            let id = line[line.index(after: open)..<line.index(before: line.endIndex)]
            list[String(id)] = line[..<open].trimmingCharacters(in: .whitespaces)
        }
        return list
    }

    /// Runner. Runs the `shortcuts` command and returns what it printed.
    private static func shortcuts(_ args: [String], timeout: TimeInterval) -> (ok: Bool, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "\(error)") }
        let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        stop.cancel()
        // `stop` sends SIGTERM; a crash ends on another signal and keeps what it printed.
        if p.terminationReason == .uncaughtSignal, p.terminationStatus == SIGTERM { return (false, "timed out after \(Int(timeout)) s") }
        return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
    }

    /// The shortcut: for each mode, "If Shortcut Input is <mode>, Toggle <mode>", then "Stop and Output" with
    /// nothing. Shortcuts' Set Focus action takes a fixed mode, so the mode can't come straight from the input.
    /// Without the last step `shortcuts run` stayed open about 20 s after the switch, until macOS added it itself.
    static func workflow(_ modes: [Mode]) -> [String: Any] {
        let input: [String: Any] = [
            "WFSerializationType": "WFTextTokenAttachment",
            "Value": ["Type": "ExtensionInput",
                      "Aggrandizements": [["Type": "WFCoercionVariableAggrandizement", "CoercionItemClass": "WFStringContentItem"]]],
        ]
        var actions: [[String: Any]] = []
        for mode in modes {
            let group = UUID().uuidString
            let condition: [String: Any] = ["WFCondition": 4, "WFInput": ["Type": "Variable", "Variable": input],
                                            "WFConditionalActionString": mode.id]
            actions.append(["WFWorkflowActionIdentifier": "is.workflow.actions.conditional", "WFWorkflowActionParameters": [
                "GroupingIdentifier": group, "WFControlFlowMode": 0,
                "WFConditions": ["WFSerializationType": "WFContentPredicateTableTemplate",
                                 "Value": ["WFActionParameterFilterPrefix": 1, "WFActionParameterFilterTemplates": [condition]]],
            ]])
            actions.append(["WFWorkflowActionIdentifier": "is.workflow.actions.dnd.set", "WFWorkflowActionParameters": [
                "Operation": "Toggle", "FocusModes": ["Identifier": mode.id, "DisplayString": mode.name],
            ]])
            actions.append(["WFWorkflowActionIdentifier": "is.workflow.actions.conditional", "WFWorkflowActionParameters": [
                "GroupingIdentifier": group, "WFControlFlowMode": 2,
            ]])
        }
        actions.append(["WFWorkflowActionIdentifier": "is.workflow.actions.output", "WFWorkflowActionParameters": [String: Any]()])
        return [
            "WFWorkflowName": shortcutName,
            "WFWorkflowClientVersion": "2607.0.2",
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowIcon": ["WFWorkflowIconStartColor": 4282601983, "WFWorkflowIconGlyphNumber": 59511],
            "WFWorkflowImportQuestions": [Any](),
            "WFWorkflowTypes": [Any](),
            "WFWorkflowHasShortcutInputVariables": true,
            "WFWorkflowInputContentItemClasses": ["WFStringContentItem", "WFGenericFileContentItem"],
            "WFWorkflowOutputContentItemClasses": [Any](),
            "WFWorkflowHasOutputFallback": false,
            "WFWorkflowActions": actions,
        ]
    }

    // MARK: Helpers

    /// A mode's color name ("systemIndigoColor") as #RRGGBB for the widget.
    private static func hex(_ name: String?) -> String {
        let sel = NSSelectorFromString(name ?? "")
        let colors = NSColor.self as AnyObject
        guard colors.responds(to: sel), let color = colors.perform(sel)?.takeUnretainedValue() as? NSColor,
              let rgb = color.usingColorSpace(.sRGB) else { return "accent" }
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }

    private static func alwaysShown() -> Bool {
        let domain = "com.apple.controlcenter" as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        return CFPreferencesCopyValue("FocusModes" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? Int == alwaysShow
    }

    /// One of Apple's menu bar items by identifier. macOS 27 keeps them in MenuBarAgent's extras bar, each in
    /// a wrapper group; macOS 26 in Control Center's.
    private static func appleItem(_ id: String) -> AXUIElement? {
        for bundle in [Tray.agentBundle, "com.apple.controlcenter"] {
            guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.processIdentifier else { continue }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            guard let bar = Tray.attr(app, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { continue }
            if let item = find(id, in: bar as! AXUIElement, depth: 2) { return item }
        }
        return nil
    }

    private static func find(_ id: String, in e: AXUIElement, depth: Int) -> AXUIElement? {
        for child in Tray.children(e) {
            if Tray.attr(child, kAXIdentifierAttribute) as? String == id { return child }
            if depth > 1, let hit = find(id, in: child, depth: depth - 1) { return hit }
        }
        return nil
    }
}
