import AppKit

// Run with app/test.sh. Checks the update rules that decide when HyprMac installs itself, how it reads Focus, and
// how it reads and writes OmniWM's settings.luau.
// main.swift is not compiled here, so the one thing the other files expect from it is declared below.
let hyprmacVersion = "0.2.0"
Log.muted = true // never write test lines to the real ~/.local/state/hyprmac/hyprmac.log

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { print("FAIL \(what) (line \(line))"); failures += 1 }
}
func v(_ text: String) -> Updater.Version { Updater.Version(text)! }

// Versions
expect(Updater.Version("v0.3.0") == v("0.3.0"), "v prefix is ignored")
expect(v("0.10.0") > v("0.9.9"), "0.10.0 is newer than 0.9.9")
expect(Updater.Version("0.3") == nil && Updater.Version("0.3.0-beta") == nil && Updater.Version("") == nil, "only three plain numbers are a version")

let now = Date()
let hour: TimeInterval = 3600

// When the feed is read
expect(Updater.Policy.isDue(lastCheck: nil, now: now), "never checked: due")
expect(!Updater.Policy.isDue(lastCheck: now.addingTimeInterval(-2 * hour), now: now), "checked 2 h ago: not due")
expect(Updater.Policy.isDue(lastCheck: now.addingTimeInterval(-24 * hour), now: now), "checked 24 h ago: due")
expect(Updater.Policy.isDue(lastCheck: now.addingTimeInterval(hour), now: now), "a check stamped in the future (clock change): due")

// Quiet moments
let wait = Updater.Policy.idleNeeded
expect(!Updater.Policy.isQuiet(idle: 10, afterLaunch: false, submapActive: false, recording: false), "typing a moment ago: not quiet")
expect(!Updater.Policy.isQuiet(idle: wait - 1, afterLaunch: false, submapActive: false, recording: false), "just under the idle wait: not quiet")
expect(Updater.Policy.isQuiet(idle: wait, afterLaunch: false, submapActive: false, recording: false), "idle for the wait: quiet")
expect(Updater.Policy.isQuiet(idle: 0, afterLaunch: true, submapActive: false, recording: false), "right after login or a relaunch: quiet, no idle wait")
expect(!Updater.Policy.isQuiet(idle: 3600, afterLaunch: true, submapActive: true, recording: false), "a submap is held: never quiet")
expect(!Updater.Policy.isQuiet(idle: 3600, afterLaunch: true, submapActive: false, recording: true), "record mode or prompter up: never quiet")

// What may install by itself
expect(Updater.Policy.mayInstall(automatic: true, candidate: v("0.3.0"), current: v("0.2.0"), failed: nil), "newer release, switch on: installs")
expect(!Updater.Policy.mayInstall(automatic: false, candidate: v("0.3.0"), current: v("0.2.0"), failed: nil), "switch off: does not install")
expect(!Updater.Policy.mayInstall(automatic: true, candidate: v("0.2.0"), current: v("0.2.0"), failed: nil), "same version: does not install")
expect(!Updater.Policy.mayInstall(automatic: true, candidate: v("0.1.0"), current: v("0.2.0"), failed: nil), "older release: does not install")
expect(!Updater.Policy.mayInstall(automatic: true, candidate: v("0.3.0"), current: v("0.2.0"), failed: v("0.3.0")), "a version that failed once is not retried by itself")
expect(Updater.Policy.mayInstall(automatic: true, candidate: v("0.3.1"), current: v("0.2.0"), failed: v("0.3.0")), "a later version after a failure is tried")

// The switches in hyprland.conf
expect(Updater.Mode(signed: true, checks: nil, automatic: nil) == .automatic, "default: automatic")
expect(Updater.Mode(signed: true, checks: true, automatic: true) == .automatic, "both on: automatic")
expect(Updater.Mode(signed: true, checks: nil, automatic: false) == .notifyOnly, "auto_update = false: notify only")
expect(Updater.Mode(signed: true, checks: false, automatic: nil) == .off, "check_updates = false: off")
expect(Updater.Mode(signed: true, checks: false, automatic: true) == .off, "check_updates = false beats auto_update = true")
expect(Updater.Mode(signed: false, checks: nil, automatic: nil) == .sourceBuild, "a source build never updates itself")

// The config parser feeds those switches
let conf = NSTemporaryDirectory() + "hyprmac-test-\(getpid()).conf"
try? "hyprmac {\n    auto_update = false\n    check_updates = on\n}\n".write(toFile: conf, atomically: true, encoding: .utf8)
let config = HyprConfig.load(path: conf)
try? FileManager.default.removeItem(atPath: conf)
expect(config.bool("hyprmac:auto_update") == false, "config: auto_update = false reads as false")
expect(config.bool("hyprmac:check_updates") == true, "config: check_updates = on reads as true")
expect(config.bool("hyprmac:missing") == nil, "config: an absent key reads as nil (the default applies)")

// The installer job: runs the app's own install.sh outside the agent, clears the staged app, removes itself.
func installerJobTest(installScript: String, version: String) -> (ran: String?, failedMarker: String?, stagedLeft: Bool, jobLeft: Bool) {
    let fm = FileManager.default
    let root = NSTemporaryDirectory() + "hyprmac-job-test-\(getpid())-\(UInt32.random(in: 0...9999))"
    let app = root + "/staged/HyprMac.app"
    let label = "com.hunterbohm.hyprmac.updater-test\(getpid())"
    try! fm.createDirectory(atPath: app + "/Contents/Resources", withIntermediateDirectories: true)
    try! installScript.replacingOccurrences(of: "@ROOT@", with: root).write(toFile: app + "/Contents/Resources/install.sh", atomically: true, encoding: .utf8)
    try! Updater.launchInstaller(app: URL(fileURLWithPath: app), version: Updater.Version(version)!, label: label, stateDir: root,
                                 failed: root + "/failed", staged: root + "/staged")
    for _ in 0..<100 where fm.fileExists(atPath: root + "/staged") { Thread.sleep(forTimeInterval: 0.1) }
    Thread.sleep(forTimeInterval: 0.5)
    let uid = getuid()
    let listed = Process(); listed.executableURL = URL(fileURLWithPath: "/bin/launchctl"); listed.arguments = ["print", "gui/\(uid)/\(label)"]
    listed.standardOutput = FileHandle.nullDevice; listed.standardError = FileHandle.nullDevice
    try! listed.run(); listed.waitUntilExit()
    let result = (try? String(contentsOfFile: root + "/ran", encoding: .utf8), try? String(contentsOfFile: root + "/failed", encoding: .utf8),
                  fm.fileExists(atPath: root + "/staged"), listed.terminationStatus == 0)
    if listed.terminationStatus == 0 { let kill = Process(); kill.executableURL = URL(fileURLWithPath: "/bin/launchctl"); kill.arguments = ["bootout", "gui/\(uid)/\(label)"]; try? kill.run(); kill.waitUntilExit() }
    try? fm.removeItem(atPath: root)
    return result
}
let good = installerJobTest(installScript: "#!/bin/bash\necho \"$@\" > @ROOT@/ran\n", version: "0.3.0")
expect(good.ran == "--no-wait\n", "installer job runs the app's own install.sh --no-wait")
expect(good.failedMarker == nil && !good.stagedLeft && !good.jobLeft, "installer job success: no failed marker, staged app cleared, job removed")
let bad = installerJobTest(installScript: "#!/bin/bash\nexit 3\n", version: "0.3.0")
expect(bad.failedMarker == "0.3.0" && !bad.stagedLeft && !bad.jobLeft, "installer job failure: version marked failed, staged app cleared, job removed")

// Focus: reading macOS's Focus files (shapes copied from macOS 26.5) and the shortcut list
let modeStore: [String: Any] = ["modeConfigurations": [
    "com.apple.focus.work": ["created": 200.0, "mode": ["name": "Work", "symbolImageName": "person.lanyardcard.fill", "tintColorName": "systemTealColor"]],
    "com.apple.donotdisturb.mode.default": ["created": 100.0, "mode": ["name": "Do Not Disturb", "symbolImageName": "moon.fill", "tintColorName": "systemIndigoColor"]],
    "com.apple.focus.made-up": ["created": 300.0, "mode": ["name": "Made Up", "symbolImageName": "no.such.symbol.here", "tintColorName": "noSuchColor"]],
]]
let focusModes = Focus.modes(from: modeStore)
expect(focusModes.map(\.id) == ["com.apple.donotdisturb.mode.default", "com.apple.focus.work", "com.apple.focus.made-up"], "focus modes: oldest first")
expect(focusModes[0].symbol == "moon.fill" && focusModes[0].tint.hasPrefix("#") && focusModes[0].tint.count == 7, "focus mode: symbol kept, tint as #RRGGBB")
expect(focusModes[1].symbol == "lanyardcard.fill", "focus mode: Work's private symbol becomes its public look-alike, not the moon")
expect(focusModes[2].symbol == "moon.fill" && focusModes[2].tint == "accent", "focus mode: unknown symbol and color fall back")
let onStore: [String: Any] = ["storeAssertionRecords": [
    ["assertionStartDateTimestamp": 10.0, "assertionDetails": ["assertionDetailsModeIdentifier": "com.apple.focus.work"]],
    ["assertionStartDateTimestamp": 20.0, "assertionDetails": ["assertionDetailsModeIdentifier": "com.apple.donotdisturb.mode.default"]],
]]
expect(Focus.activeMode(in: onStore) == "com.apple.donotdisturb.mode.default", "focus: the newest record is the mode that is on")
let offStore: [String: Any] = ["storeInvalidationRecords": [["invalidationDateTimestamp": 30.0], ["invalidationDateTimestamp": 40.0]]]
expect(Focus.activeMode(in: offStore) == nil, "focus: no records means off")
expect(Focus.lastEnd(in: offStore) == Date(timeIntervalSinceReferenceDate: 40), "focus: the newest invalidation is when it ended")
let listed = Focus.shortcutList("HyprMac Focus (8F9F9420-D613-48A0-85F8-E4EB9EBD4297)\nMy (odd) one (A72F1DEB)\nno identifier\n")
expect(listed == ["8F9F9420-D613-48A0-85F8-E4EB9EBD4297": "HyprMac Focus", "A72F1DEB": "My (odd) one"], "shortcut list: name and identifier per line")
let flow = Focus.workflow(Array(focusModes.prefix(2)))
let steps = flow["WFWorkflowActions"] as? [[String: Any]] ?? []
let ids = steps.map { $0["WFWorkflowActionIdentifier"] as? String ?? "" }
expect(ids == ["is.workflow.actions.conditional", "is.workflow.actions.dnd.set", "is.workflow.actions.conditional",
               "is.workflow.actions.conditional", "is.workflow.actions.dnd.set", "is.workflow.actions.conditional",
               "is.workflow.actions.output"], "focus shortcut: If, Toggle, End If per mode, then Stop and Output")
let toggleWork = steps[4]["WFWorkflowActionParameters"] as? [String: Any]
expect((toggleWork?["FocusModes"] as? [String: Any])?["Identifier"] as? String == "com.apple.focus.work" && toggleWork?["Operation"] as? String == "Toggle", "focus shortcut: toggles that mode")
expect((try? PropertyListSerialization.data(fromPropertyList: flow, format: .binary, options: 0)) != nil, "focus shortcut: writes as a property list")

// Focus files: macOS lets an app without Full Disk Access see the file but not open it
let focusDir = FileManager.default.temporaryDirectory.appendingPathComponent("hyprmac-focus-test-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: focusDir, withIntermediateDirectories: true)
let goodFile = focusDir.appendingPathComponent("good.json"), lockedFile = focusDir.appendingPathComponent("locked.json"),
    halfFile = focusDir.appendingPathComponent("half.json")
try! Data(#"{"data":[{"storeAssertionRecords":[]}],"header":{}}"#.utf8).write(to: goodFile)
try! Data(#"{"data":[{"#.utf8).write(to: halfFile)
try! Data("{}".utf8).write(to: lockedFile)
try! FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedFile.path)
if case .record(let r) = Focus.read(goodFile) { expect(r["storeAssertionRecords"] != nil, "focus file: first record read") } else { expect(false, "focus file: first record read") }
if case .denied = Focus.read(lockedFile) { expect(true, "focus file: can't open it means no access") } else { expect(false, "focus file: can't open it means no access") }
if case .unreadable = Focus.read(halfFile) { expect(true, "focus file: half written means try again") } else { expect(false, "focus file: half written means try again") }
if case .record(let r) = Focus.read(focusDir.appendingPathComponent("none.json")) { expect(r.isEmpty, "focus file: missing reads as empty") } else { expect(false, "focus file: missing reads as empty") }
try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedFile.path)
try? FileManager.default.removeItem(at: focusDir)

// OmniWM's settings.luau: read and written back unchanged, in OmniWM's own layout (shapes copied from OmniWM 0.9)
let settingsText = """
--!strict
local settings: OmniWMSettings = {
    borders = {
        color = {
            alpha = 0.6667,
            blue = 1,
            green = 0.5529,
            red = 0.298,
        },
        enabled = true,
        gradient = {
            direction = "topLeftToBottomRight",
            enabled = true,
            ["end"] = {
                alpha = 0.6667,
                blue = 0.2784,
                green = 0.702,
                red = 1,
            },
            start = {
                alpha = 1,
                blue = 1,
                green = 1,
                red = 1,
            },
        },
        width = 2,
    },
    gaps = {
        outer = {
            bottom = 10,
            left = 10,
            right = 10,
            top = 42,
        },
        size = 10,
    },
    general = {
        hotkeysEnabled = true,
        hyperKeyModifiers = "Control+Option+Shift+Command",
    },
    keyboardModes = {},
    monitorGapOverrides = {
        {
            id = "manual-row",
            monitorName = "Studio \\"Display\\"",
            outerGapTop = 5,
        },
    },
    niri = {
        containerPrimarySpanPresets = {
            0.3333333333333333,
            0.5,
        },
        edgePeekPercent = -1.5,
    },
    workspaces = {
        {
            displayName = "Desk",
            id = "A",
            layoutType = "default",
            monitorAssignment = {
                output = {
                    name = "Odyssey",
                },
                type = "specificDisplay",
            },
            name = "1",
        },
    },
}
return settings
"""
let settingsFile = try? SettingsFile(settingsText)
expect(settingsFile?.text == settingsText, "settings.luau: written back exactly as OmniWM wrote it")
if let f = settingsFile {
    expect(f.settings.find("niri")?.find("containerPrimarySpanPresets")?.items == [.number(1.0 / 3), .number(0.5)], "settings.luau: number lists read")
    expect(f.settings.find("monitorGapOverrides")?.items.count == 1, "settings.luau: lists of tables read")
    expect(f.settings.find("borders", "gradient", "end")?.number("red") == 1, "settings.luau: [\"end\"] keys read")

    f.settings.table("general")["hotkeysEnabled"] = .bool(false)
    f.settings.table("borders")["gradient"] = nil
    f.settings.table("focus")["followsMouse"] = .bool(true)
    let edited = f.text
    expect(edited.contains("        hotkeysEnabled = false,\n        hyperKeyModifiers"), "settings.luau: a changed key stays in place")
    expect(!edited.contains("gradient"), "settings.luau: a removed table is gone")
    expect(edited.contains("    focus = {\n        followsMouse = true,\n    },\n    gaps = {"), "settings.luau: a new table goes in name order")
    expect((try? SettingsFile(edited))?.text == edited, "settings.luau: an edited file reads back the same")
}
expect((try? SettingsFile("return {}")) == nil, "settings.luau: a file without `local settings` is refused")
expect((try? SettingsFile("local settings = { a = ")) == nil, "settings.luau: a cut-off file is refused")
expect(LuauTable.writeKey("end") == "[\"end\"]" && LuauTable.writeKey("monitor-1") == "[\"monitor-1\"]" && LuauTable.writeKey("size") == "size",
       "settings.luau: reserved words and other non-names are quoted keys")

let tricky = "local settings = {\n    --[[ raiseOnMouseFocus = true,\n    --]]\n    --[==[ a ]] b ]==]\n    a = \"Work\\x20Apps \\u{e9}\\65\\z  \\t\",\n}\n"
if let f = try? SettingsFile(tricky) {
    expect(f.settings.fields.keys.sorted() == ["a"], "settings.luau: block comments hide what they wrap")
    expect(f.settings.string("a") == "Work Apps \u{e9}A\t", "settings.luau: \\x, \\u{}, \\ddd and \\z escapes read")
    expect((try? SettingsFile(f.text))?.settings.string("a") == "Work Apps \u{e9}A\t", "settings.luau: escaped strings read back the same")
} else { expect(false, "settings.luau: block comments and escapes read") }

// Workspace rules on settings.luau
let wsConf = NSTemporaryDirectory() + "hyprmac-ws-\(getpid()).conf"
try? "general {\n    layout = dwindle\n}\nworkspace = 1, layout:scrolling\nworkspace = 3, monitor:secondary, layout:scrolling\n".write(toFile: wsConf, atomically: true, encoding: .utf8)
let wsConfig = HyprConfig.load(path: wsConf)
try? FileManager.default.removeItem(atPath: wsConf)
if let f = try? SettingsFile(settingsText) {
    OmniSettings.applyWorkspaces(wsConfig, f.settings)
    let list = f.settings.find("workspaces")!.items.compactMap { item -> LuauTable? in if case .table(let t) = item { return t }; return nil }
    expect(list.count == 2, "workspaces: a missing workspace from the config is added")
    expect(list[0].string("displayName") == "Desk" && list[0].find("monitorAssignment")?.string("type") == "specificDisplay"
           && list[0].string("layoutType") == "niri",
           "workspaces: a rule without a monitor keeps a display-specific workspace's assignment and label, and sets its layout")
    let named = try! SettingsFile(settingsText)
    let webConf = NSTemporaryDirectory() + "hyprmac-ws-web-\(getpid()).conf"
    try? "workspace = 1, name:Web\n".write(toFile: webConf, atomically: true, encoding: .utf8)
    OmniSettings.applyWorkspaces(HyprConfig.load(path: webConf), named.settings)
    try? FileManager.default.removeItem(atPath: webConf)
    if case .table(let first)? = named.settings.find("workspaces")?.items.first {
        expect(first.string("displayName") == "Web" && first.find("monitorAssignment")?.string("type") == "specificDisplay",
               "workspaces: a rule's name: renames a display-specific workspace and keeps its assignment")
    } else { expect(false, "workspaces: a rule's name: renames a display-specific workspace and keeps its assignment") }
    expect(list[1].string("name") == "3" && list[1].string("layoutType") == "niri" && list[1].find("monitorAssignment")?.string("type") == "secondary",
           "workspaces: a new workspace gets the rule's monitor and layout")
}

// Reading mode: HyprMac's side is OmniWM marks (the tiling and floating back are tested in reading-mode.luau)
/// OmniWM's marks as `ReadingWindows` sees them: `window mark list/set/remove` (set marks the focused window, and a name
/// another window has is refused), `window toggle-floating` and `query windows --focused`.
final class FakeMarks {
    var marks: [ReadingWindows.Mark] = []
    var focused = "ow_A"
    var calls: [[String]] = []
    var answers = true

    func run(_ args: [String]) -> Dispatchers.Result {
        calls.append(args)
        guard answers else { return Dispatchers.Result(status: 1, output: "error: not running") }
        switch Array(args.prefix(3)) {
        case ["window", "mark", "list"]:
            let rows = marks.map { ["name": $0.name, "id": $0.window] }
            let json: [String: Any] = ["ok": true, "result": ["kind": "window-marks", "payload": ["marks": rows]]]
            return Dispatchers.Result(status: 0, output: String(data: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8)!)
        case ["window", "mark", "set"]:
            if let m = marks.first(where: { $0.name == args[3] }) {
                return m.window == focused ? Dispatchers.Result(status: 0, output: "executed") : Dispatchers.Result(status: 1, output: "error: mark_in_use")
            }
            marks.append(.init(name: args[3], window: focused))
        case ["window", "mark", "remove"]:
            guard marks.contains(where: { $0.name == args[3] }) else { return Dispatchers.Result(status: 1, output: "error: unknown_mark") }
            marks.removeAll { $0.name == args[3] }
        case ["query", "windows", "--focused"]:
            let json: [String: Any] = ["ok": true, "result": ["kind": "windows", "payload": ["windows": [["id": focused]]]]]
            return Dispatchers.Result(status: 0, output: String(data: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8)!)
        default:
            break
        }
        return Dispatchers.Result(status: 0, output: "executed")
    }
    var toggled: [String] { calls.filter { $0.starts(with: ["window", "toggle-floating"]) }.map { $0[2] } }
    var names: Set<String> { Set(marks.map(\.name)) }
}

var fm = FakeMarks()
ReadingWindows.toggle(window: "ow_A", floating: false, maxWidth: 1600, omni: fm.run)
expect(fm.names == ["hyprmac-reading:1600:ow_A"] && fm.toggled == ["ow_A"], "reading mode: ⌥⇧F marks the tiled window, then floats it")
expect(fm.calls.firstIndex { $0.starts(with: ["window", "mark", "set"]) }! < fm.calls.firstIndex { $0.starts(with: ["window", "toggle-floating"]) }!,
       "reading mode: the mark is set before the float, so OmniWM's module sees a reading window float")
fm.calls = []
ReadingWindows.toggle(window: "ow_A", floating: false, maxWidth: 1200, omni: fm.run)
expect(fm.names == ["hyprmac-reading:1200:ow_A"] && fm.toggled == ["ow_A"], "reading mode: ⌥⇧F on a tiled reading window floats it with the new width")
fm.calls = []
ReadingWindows.toggle(window: "ow_A", floating: true, maxWidth: 1600, omni: fm.run)
expect(fm.names.isEmpty && fm.toggled == ["ow_A"], "reading mode: ⌥⇧F on the floating column tiles it and ends reading mode")
fm = FakeMarks(); fm.marks = [.init(name: "hyprmac-reading:1600:ow_B", window: "ow_B"), .init(name: "work", window: "ow_A")]
ReadingWindows.toggle(window: "ow_A", floating: true, maxWidth: 1600, omni: fm.run)
expect(fm.names == ["hyprmac-reading:1600:ow_B", "work"] && fm.toggled == ["ow_A"],
       "reading mode: ⌥⇧F on another floating window just tiles it; other marks stay")
fm = FakeMarks(); fm.answers = false
ReadingWindows.toggle(window: "ow_A", floating: false, maxWidth: 1600, omni: fm.run)
expect(fm.toggled.isEmpty, "reading mode: a window OmniWM won't mark isn't floated")

// togglefloating and scratchpads end reading mode for the focused window only
fm = FakeMarks(); fm.marks = [.init(name: "hyprmac-reading:1600:ow_A", window: "ow_A"), .init(name: "hyprmac-reading:900:ow_B", window: "ow_B")]
ReadingWindows.forgetFocused(omni: fm.run)
expect(fm.names == ["hyprmac-reading:900:ow_B"], "reading mode: togglefloating forgets the focused reading window")
fm.focused = "ow_C"; ReadingWindows.forgetFocused(omni: fm.run)
expect(fm.names == ["hyprmac-reading:900:ow_B"], "reading mode: togglefloating on another window keeps the others")
fm = FakeMarks(); ReadingWindows.forgetFocused(omni: fm.run)
expect(fm.calls == [["window", "mark", "list", "--json"]], "reading mode: with nothing in reading mode, togglefloating asks nothing more")

// movewindow on Dwindle: frames from OmniWM's tree
func branch(_ orientation: String, _ ratio: Double) -> [String: Any] { ["kind": "split", "orientation": orientation, "ratio": ratio] }
func leaf(_ members: String...) -> [String: Any] { ["kind": "leaf", "members": members, "active": 1] }
let three = [branch("horizontal", 1.2), leaf("ow_A"), branch("vertical", 1), leaf("ow_B"), leaf("ow_C")]
expect(DwindleTree.frames(nodes: three, visible: ["ow_A", "ow_B", "ow_C"]) == [
    "ow_A": CGRect(x: 0, y: 0, width: 6000, height: 10000),
    "ow_B": CGRect(x: 6000, y: 0, width: 4000, height: 5000),
    "ow_C": CGRect(x: 6000, y: 5000, width: 4000, height: 5000),
], "dwindle tree: the first child is left or lower, and a ratio of 1 is even")
expect(DwindleTree.frames(nodes: three, visible: ["ow_A", "ow_C"])?["ow_C"] == CGRect(x: 6000, y: 0, width: 4000, height: 10000),
       "dwindle tree: a hidden window takes no room")
expect(DwindleTree.frames(nodes: [leaf("ow_A", "ow_B")], visible: ["ow_B"]) == ["ow_B": CGRect(x: 0, y: 0, width: 10000, height: 10000)],
       "dwindle tree: a tab group is one tile")
expect(DwindleTree.frames(nodes: three, visible: ["ow_A", "ow_D"]) == nil, "dwindle tree: a window that isn't in the tree yet means no frames")
expect(DwindleTree.frames(nodes: Array(three.dropLast()), visible: ["ow_A", "ow_B"]) == nil, "dwindle tree: a tree cut short means no frames")

// movetoworkspace: the module follows the moved window only while something is in reading mode
fm = FakeMarks()
expect(!ReadingWindows.handFollowToModule(omni: fm.run) && fm.marks.isEmpty, "reading mode: nothing in reading mode, HyprMac follows the move itself")
fm.marks = [.init(name: "hyprmac-reading:1600:ow_B", window: "ow_B")]
expect(ReadingWindows.handFollowToModule(omni: fm.run) && fm.marks.contains(.init(name: "hyprmac-follow", window: "ow_A")),
       "reading mode: with a reading window, the moved window is marked for the module to follow")
fm.focused = "ow_C"
expect(ReadingWindows.handFollowToModule(omni: fm.run) && fm.marks.filter({ $0.name == "hyprmac-follow" }) == [.init(name: "hyprmac-follow", window: "ow_C")],
       "reading mode: a follow mark left from a move that never happened moves to the window moving now")
ReadingWindows.dropFollow(omni: fm.run)
expect(!fm.names.contains("hyprmac-follow"), "reading mode: a move that didn't happen drops its follow mark")
fm = FakeMarks(); fm.answers = false
expect(!ReadingWindows.handFollowToModule(omni: fm.run), "reading mode: OmniWM not answering, HyprMac follows the move itself")

// The module: install.sh copies it into OmniWM's config, and init.luau loads it with this line
let moduleSource = (try? String(contentsOfFile: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../config/omniwm/reading-mode.luau").path, encoding: .utf8)) ?? ""
expect(moduleSource.contains(ReadingWindows.prefix) && moduleSource.contains(ReadingWindows.followMark),
       "reading mode: the OmniWM module uses the mark names HyprMac sets")

// OmniWM's socket. The payloads are what omniwmctl 0.9.6 sends for the same arguments.
let wire: [(String, String, String)] = [
    ("command switch-workspace 3", "command", #"{"arguments":{"workspaceNumber":3},"name":"switch-workspace"}"#),
    ("command switch-workspace anywhere 3", "command", #"{"arguments":{"workspaceNumber":3},"name":"switch-workspace-anywhere"}"#),
    ("command switch-workspace prev", "command", #"{"name":"switch-workspace-previous"}"#),
    ("command move-to-workspace down", "command", #"{"name":"move-to-workspace-down"}"#),
    ("command focus left", "command", #"{"arguments":{"direction":"left"},"name":"focus"}"#),
    ("command focus-monitor prev", "command", #"{"name":"focus-monitor-previous"}"#),
    ("command scratchpad toggle 1", "command", #"{"arguments":{"scratchpadIndex":1},"name":"scratchpad-toggle"}"#),
    ("command resize horizontal grow", "command", #"{"arguments":{"axis":"horizontal","operation":"grow"},"name":"resize"}"#),
    ("command toggle-split", "command", #"{"name":"toggle-split"}"#),
    ("window navigate ow_abc", "window", #"{"name":"navigate","windowId":"ow_abc"}"#),
    ("window mark list --json", "window-mark", #"{"name":"list"}"#),
    ("window mark set hyprmac-follow", "window-mark", #"{"mark":"hyprmac-follow","name":"set"}"#),
    ("query windows --visible --fields id,is-focused --format json", "query",
     #"{"fields":["id","is-focused"],"name":"windows","selectors":{"visible":true}}"#),
    ("query windows --bundle-id com.x.y --format json", "query", #"{"fields":[],"name":"windows","selectors":{"bundleId":"com.x.y"}}"#),
]
for (args, kind, payload) in wire {
    let r = OmniSocket.translate(args.components(separatedBy: " "))
    let json = r.flatMap { try? JSONSerialization.data(withJSONObject: $0.payload, options: .sortedKeys) }.map { String(decoding: $0, as: UTF8.self) }
    expect(r?.kind == kind && json == payload, "socket: \(args)")
}
for args in ["command set-container-primary-span +10%", "query windows --sort mru --format json", "query windows", "shell set a b", "ping"] {
    expect(OmniSocket.translate(args.components(separatedBy: " ")) == nil, "socket: \(args) is left to omniwmctl")
}

/// A stand-in OmniWM: answers each request line with `answer`, or hangs up when that is nil.
final class FakeOmni {
    static let path = NSTemporaryDirectory() + "hm-\(getpid()).sock"
    private let lock = NSLock()
    private var log: [[[String: Any]]] = []
    var answer: ([String: Any]) -> [String: Any]? = { _ in ["ok": true, "status": "executed"] }
    /// The requests received, by connection.
    var connections: [[[String: Any]]] { lock.withLock { defer { log = [] }; return log } }

    init() {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(FakeOmni.path.utf8)) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        unlink(FakeOmni.path)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        listen(fd, 8)
        Thread.detachNewThread { [self] in while true { serve(accept(fd, nil, nil)) } }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        lock.withLock { log.append([]) }
        guard let file = fdopen(dup(fd), "r") else { return }
        defer { fclose(file) }
        while let raw = fgetln(file, &length) {
            let request = try! JSONSerialization.jsonObject(with: Data(bytes: raw, count: length)) as! [String: Any]
            lock.withLock { log[log.count - 1].append(request) }
            guard var reply = answer(request) else { return }
            reply["id"] = request["id"]
            let line = try! JSONSerialization.data(withJSONObject: reply) + [0x0A]
            _ = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
        }
    }
    private var length = 0
}
let omni = FakeOmni()
setenv("OMNIWM_SOCKET", FakeOmni.path, 1)
// Stands in for omniwmctl: notes that it ran, and succeeds.
let ctl = NSTemporaryDirectory() + "hm-\(getpid())-ctl", ctlRan = ctl + ".ran"
try! "#!/bin/sh\necho \"$@\" >> '\(ctlRan)'\n".write(toFile: ctl, atomically: true, encoding: .utf8)
chmod(ctl, 0o755)
Dispatchers.omniwmctlPath = ctl
func ctlCalls() -> [String] {
    defer { try? FileManager.default.removeItem(atPath: ctlRan) }
    return ((try? String(contentsOfFile: ctlRan, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}
let split = ["command", "toggle-split"], swap = ["command", "swap-split"]

var both = Dispatchers.omniwmctlTogether([split, swap])
expect(both.map(\.ok) == [true, true] && omni.connections.map(\.count) == [2] && ctlCalls().isEmpty,
       "socket: calls made together share one connection, and no omniwmctl starts")

omni.answer = { r in (r["payload"] as? [String: Any])?["name"] as? String == "swap-split"
    ? ["ok": false, "status": "error", "code": "layout_mismatch"] : ["ok": true, "status": "executed"] }
both = Dispatchers.omniwmctlTogether([split, swap], quiet: true)
expect(both.map(\.ok) == [true, false] && both[1].output.contains("layout_mismatch") && ctlCalls().isEmpty,
       "socket: each answer goes to its own call, and a command OmniWM turned down is not tried again")
expect(Dispatchers.omniCommand(["swap-split"], ["toggle-split"]), "socket: a layout mismatch still tries the other layout's command")
_ = omni.connections

omni.answer = { r in r["version"] as? Int == 26 ? ["ok": true, "status": "executed", "version": 26]
    : ["ok": false, "status": "error", "code": "protocol_mismatch", "version": 26] }
expect(Dispatchers.omniwmctl(split).ok && omni.connections.count == 2 && ctlCalls().isEmpty, "socket: a newer OmniWM's protocol version is picked up")
expect(Dispatchers.omniwmctl(split).ok && omni.connections.count == 1, "socket: and remembered")

omni.answer = { r in (r["payload"] as? [String: Any])?["name"] as? String == "swap-split" ? nil
    : r["version"] as? Int == 27 ? ["ok": true, "status": "executed", "version": 27]
    : ["ok": false, "status": "error", "code": "protocol_mismatch", "version": 27] }
both = Dispatchers.omniwmctlTogether([split, swap], quiet: true)
let swaps = omni.connections.joined().filter { ($0["payload"] as? [String: Any])?["name"] as? String == "swap-split" }
expect(both.map(\.ok) == [true, false] && swaps.count == 1 && ctlCalls().isEmpty,
       "socket: a new version resends only the calls OmniWM refused, not one it left unanswered")

omni.answer = { r in r["kind"] as? String == "query"
    ? ["ok": true, "version": 27, "result": ["payload": ["windows": [["id": "ow_1"]]]]] : ["ok": true, "status": "executed", "version": 27] }
Dispatchers.run("movetoworkspace", "3", sync: true)
expect(omni.connections.last?.compactMap { ($0["payload"] as? [String: Any])?["name"] as? String } == ["move-to-workspace", "navigate"] && ctlCalls().isEmpty,
       "socket: moving a window and following it go out in one write")

var looks = 0
omni.answer = { r in
    guard r["kind"] as? String == "query" else { return ["ok": true, "status": "executed", "version": 27] }
    looks += 1
    return ["ok": true, "version": 27, "result": ["payload": ["windows": [["id": looks < 4 ? "ow_1" : "ow_2"]]]]]
}
Dispatchers.run("killactive", "", sync: true)
expect(looks == 4, "close: the next key waits until OmniWM stops naming the closed window")

// Workspace 8, just switched to: what OmniWM says of the focus, look by look, and how many windows are here.
func pressed(_ dispatcher: String, _ arg: String = "", focus: [[[String: Any]]], windowsHere: Int, focusHere: String? = nil) -> [String] {
    var look = 0
    omni.answer = { r in
        let payload: [String: Any], asked = r["payload"] as? [String: Any], fields = Set(asked?["fields"] as? [String] ?? [])
        switch asked?["name"] as? String {
        case "windows" where fields.isSubset(of: ["id", "hidden-reason"]):
            payload = ["windows": focus[min(look, focus.count - 1)]]
            look += 1
        case "workspaces" where fields == ["window-counts", "focused-window-id"]:   // the counts come back as "counts"
            var here: [String: Any] = ["counts": ["total": windowsHere]]
            here["focusedWindowId"] = focusHere
            payload = ["workspaces": [here]]
        default: return r["kind"] as? String == "query" ? ["ok": false, "status": "error", "code": "invalid_arguments"] : ["ok": true, "status": "executed", "version": 27]
        }
        return ["ok": true, "version": 27, "result": ["payload": payload]]
    }
    _ = omni.connections
    Dispatchers.run(dispatcher, arg, sync: true)
    return omni.connections.joined().filter { $0["kind"] as? String == "command" }.compactMap { ($0["payload"] as? [String: Any])?["name"] as? String }
}
let left: [[String: Any]] = [["id": "ow_1", "hiddenReason": "workspace-inactive"]], arrived: [[String: Any]] = [["id": "ow_2"]]
for (dispatcher, arg) in [("killactive", ""), ("togglefloating", ""), ("fullscreen", "1"), ("movetoworkspace", "3"), ("movetoworkspacesilent", "special")] {
    expect(pressed(dispatcher, arg, focus: [[]], windowsHere: 0).isEmpty, "\(dispatcher): nothing happens on an empty workspace")
}
expect(pressed("togglefloating", focus: [left], windowsHere: 0).isEmpty, "focus: a window left behind on another workspace doesn't count")
expect(pressed("togglefloating", focus: [left], windowsHere: 2, focusHere: "ow_2").isEmpty, "focus: nor when the focus never arrives")
expect(pressed("togglefloating", focus: [left, [], arrived], windowsHere: 2) == ["toggle-focused-window-floating"], "focus: a key pressed while it is on its way waits for it")
expect(pressed("togglefloating", focus: [[]], windowsHere: 2, focusHere: "ow_2") == ["toggle-focused-window-floating"], "focus: with another app's panel in front, the workspace's own window counts")

// The last move left ow_A on the left and ow_B on the right, but on screen they are still sliding, one above the other.
omni.answer = { r in
    let name = (r["payload"] as? [String: Any])?["name"] as? String
    func window(_ id: String, _ y: Double) -> [String: Any] {
        ["id": id, "mode": "tiling", "workspace": ["id": "ws_1"], "isFocused": id == "ow_A", "frame": ["x": 0, "y": y, "width": 900, "height": 400]]
    }
    let payload: [String: Any]? = switch name {
    case "workspaces": ["workspaces": [["id": "ws_1", "number": 1, "layout": "dwindle", "isFocused": true]]]
    case "windows": ["windows": [window("ow_A", 0), window("ow_B", 410)]]
    case "dwindle-tree": ["workspace": ["id": "ws_1"], "tree": ["nodes": [branch("horizontal", 1), leaf("ow_A"), leaf("ow_B")]]]
    default: nil
    }
    return payload.map { ["ok": true, "version": 27, "result": ["payload": $0]] } ?? ["ok": true, "status": "executed", "version": 27]
}
_ = omni.connections
Dispatchers.run("movewindow", "u", sync: true)
expect(omni.connections.last?.compactMap { ($0["payload"] as? [String: Any])?["name"] as? String } == ["toggle-split", "swap-split"] && ctlCalls().isEmpty,
       "movewindow: decided from OmniWM's tree while the windows still slide")

omni.answer = { _ in ["ok": false, "status": "error", "code": "invalid_arguments"] }
expect(Dispatchers.omniwmctl(split).ok && ctlCalls() == ["command toggle-split"], "socket: a request OmniWM can't read goes to omniwmctl")

omni.answer = { _ in nil }
expect(!Dispatchers.omniwmctl(split, quiet: true).ok && ctlCalls().isEmpty, "socket: a command that may have run is never sent twice")

expect(Dispatchers.omniwmctl(["ping"]).ok && ctlCalls() == ["ping"], "socket: anything else runs omniwmctl")
unlink(FakeOmni.path)
expect(Dispatchers.omniwmctl(split).ok && ctlCalls() == ["command toggle-split"], "socket: with no socket, omniwmctl runs")
Dispatchers.run("movetoworkspace", "3", sync: true)
expect(ctlCalls().suffix(2) == ["command move-to-workspace 3", "command switch-workspace 3"], "socket: and a move still comes before its follow")
Dispatchers.run("workspace", "+1", sync: true)
expect(ctlCalls().last == "command switch-workspace next", "workspace: +1 is the next one, not number 1")
Dispatchers.run("movetoworkspace", "-1", sync: true)
expect(ctlCalls().suffix(2) == ["command move-to-workspace up", "command switch-workspace prev"], "movetoworkspace: -1 is the one before")
unlink(ctl)

// Window pictures: OmniWM's Dwindle slots on screen
let two: Glide.Frames = [1: CGRect(x: 0, y: 0, width: 0.4, height: 1), 2: CGRect(x: 0.4, y: 0, width: 0.6, height: 1)]
let screenful = CGRect(x: 2, y: 34, width: 1020, height: 672)
let fitted = TileFit(slots: two, real: [1: CGRect(x: 2, y: 34, width: 407, height: 672), 2: CGRect(x: 411, y: 34, width: 611, height: 672)])
expect(fitted?.area == screenful && fitted?.gap == 2, "pictures: the tiled area and gap are read off the windows")
expect(TileFit(slots: two, real: [1: CGRect(x: 90, y: 34, width: 407, height: 672), 2: CGRect(x: 411, y: 34, width: 611, height: 672)]) == nil, "pictures: a window still moving can't be measured")
let rough = TileFit(roughly: two, real: [1: CGRect(x: 2, y: 34, width: 403, height: 679), 2: CGRect(x: 411, y: 34, width: 611, height: 672)])
expect(rough?.area == screenful, "pictures: a terminal that keeps to whole lines leaves a rough measure")
expect(DwindleTree.slot(CGRect(x: 6000, y: 5000, width: 4000, height: 5000)) == CGRect(x: 0.6, y: 0, width: 0.4, height: 0.5), "pictures: a tile in the upper right is a slot in the upper right")
expect(!CGRect(x: 1511, y: 34, width: 1508, height: 946).isSeen(on: CGRect(x: 0, y: 0, width: 1512, height: 982)), "pictures: a window parked at the edge of the screen isn't seen")
expect(CGRect(x: 2, y: 34, width: 1508, height: 946).isSeen(on: CGRect(x: 0, y: 0, width: 1512, height: 982)), "pictures: a window in its place is")
if let fitted {
    let swapped: Glide.Frames = [2: two[1]!, 1: two[2]!]
    expect(fitted.frames(swapped, minimums: [:]) == [2: CGRect(x: 2, y: 34, width: 407, height: 672), 1: CGRect(x: 411, y: 34, width: 611, height: 672)], "pictures: windows go to their slots")
    let kept = fitted.frames(swapped, minimums: [2: CGSize(width: 574, height: 0)])
    expect(kept[2]!.isNear(CGRect(x: 2, y: 34, width: 574, height: 672)) && kept[1]!.isNear(CGRect(x: 578, y: 34, width: 444, height: 672)), "pictures: a window's minimum width moves the boundary")
    let three: Glide.Frames = [1: CGRect(x: 0, y: 0, width: 0.5, height: 1), 2: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5), 3: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)]
    let tall = fitted.frames(three, minimums: [3: CGSize(width: 600, height: 500)])
    expect(tall[3]!.isNear(CGRect(x: 422, y: 206, width: 600, height: 500)) && tall[2]!.isNear(CGRect(x: 422, y: 34, width: 600, height: 170)) && tall[1]!.isNear(CGRect(x: 2, y: 34, width: 418, height: 672)), "pictures: in both directions, and for the windows that share the side")
    // As OmniWM's tree adds up: the top edges of 1 and 2 differ in the last digit.
    let four: Glide.Frames = [1: CGRect(x: 0, y: 0, width: 0.5, height: 0.4), 2: CGRect(x: 0.5, y: 2.22e-16, width: 0.5, height: 0.28),
                              3: CGRect(x: 0.5, y: 0.28, width: 0.5, height: 0.12), 4: CGRect(x: 0, y: 0.4, width: 1, height: 0.6)]
    let uneven = fitted.frames(four, minimums: [1: CGSize(width: 574, height: 0)])
    expect(uneven[1]!.isNear(CGRect(x: 2, y: 34, width: 574, height: 268)) && uneven[2]!.isNear(CGRect(x: 578, y: 34, width: 444, height: 187)) && uneven[4]!.isNear(CGRect(x: 2, y: 304, width: 1020, height: 402)), "pictures: edges that differ by a rounding error are the same edge")
    expect(fitted.frames(three, minimums: [9: CGSize(width: 900, height: 900)]) == three.mapValues(fitted.frame), "pictures: another workspace's window changes nothing")
}

// The super key going down and up, whatever other modifiers do meanwhile
let superTap = KeyTap(), modifier = CGEvent(source: nil)!
var superKey: [Bool] = []
superTap.onSuper = { superKey.append($0) }
func modifiers(_ flags: CGEventFlags) {
    modifier.flags = flags
    superTap.handle(.flagsChanged, modifier)
}
superTap.load([], superIs: "option")
modifiers(.maskShift)
modifiers([.maskShift, .maskAlternate])
modifiers(.maskAlternate)
modifiers([])
expect(superKey == [true, false], "key tap: the super key is told apart from other modifiers")
superTap.load([], superIs: "command")
modifiers(.maskAlternate)
modifiers(.maskCommand)
expect(superKey == [true, false, true], "key tap: and follows the config")

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
