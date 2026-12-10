import Foundation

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

// Reading mode: a reading-mode window tiles while it shares its workspace and floats back once it is alone again
/// OmniWM as `ReadingWindows` sees it: `query windows` (all or `--focused`), `window toggle-floating` and
/// `window focus` / `navigate`. Windows off the focused window's workspace are hidden. `stealsFocus`: a window tiled
/// or floated on the focused workspace takes focus (the worst case). `failToggle`: ids OmniWM refuses to toggle.
final class FakeOmni {
    var windows: [ReadingWindows.Live]
    var calls: [[String]] = []
    var stealsFocus = false
    var failToggle: Set<String> = []
    var placed: [String] = []
    /// Workspaces shown on other screens.
    var alsoShown: Set<String> = []
    /// A workspace OmniWM still reports hidden (just after a switch to it).
    var lagging: String?
    init(_ windows: [ReadingWindows.Live]) { self.windows = windows }

    func run(_ args: [String]) -> Dispatchers.Result {
        calls.append(args)
        if args.starts(with: ["query", "windows"]) {
            let shown = focusedWorkspace
            let list = args.contains("--focused") ? windows.filter(\.focused) : windows
            let json: [String: Any] = ["ok": true, "result": ["kind": "windows", "payload": ["windows": list.map { w -> [String: Any] in
                ["id": w.id, "mode": w.floating ? "floating" : "tiling", "isFocused": w.focused, "isScratchpad": w.scratchpad,
                 "workspace": ["id": w.workspace, "number": 0], "pid": 42, "windowId": 7,
                 "hiddenReason": (w.workspace == shown || alsoShown.contains(w.workspace)) && w.workspace != lagging ? NSNull() : "workspace-inactive" as Any]
            }]]]
            return Dispatchers.Result(status: 0, output: String(data: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8)!)
        }
        if args.count == 3, args[0] == "window", let i = windows.firstIndex(where: { $0.id == args[2] }) {
            switch args[1] {
            case "toggle-floating":
                if failToggle.contains(args[2]) { return Dispatchers.Result(status: 1, output: "refused") }
                windows[i].floating.toggle()
                if stealsFocus, windows[i].workspace == focusedWorkspace { focus(args[2]) }
            case "focus", "navigate": focus(args[2])
            default: break
            }
            return Dispatchers.Result(status: 0, output: "executed")
        }
        return Dispatchers.Result(status: 1, output: "unexpected")
    }

    var focusedWorkspace: String? { windows.first(where: \.focused)?.workspace }
    var focused: String? { windows.first(where: \.focused)?.id }
    func focus(_ id: String) { for i in windows.indices { windows[i].focused = windows[i].id == id } }
    func mode(_ id: String) -> String { windows.first { $0.id == id }.map { $0.floating ? "floating" : "tiling" } ?? "gone" }
    var toggled: [String] { calls.filter { $0.starts(with: ["window", "toggle-floating"]) }.map { $0[2] } }

    /// `movetoworkspace` (follow) or `movetoworkspacesilent` of the focused window to `to`. Silent leaves focus on
    /// `silentFocus`, as OmniWM focuses the next window on the source workspace.
    func move(to: String, follow: Bool, silentFocus: String? = nil) {
        guard let i = windows.firstIndex(where: \.focused) else { return }
        windows[i].workspace = to
        if !follow { focus(silentFocus ?? "") }
    }

    /// `workspace`: show `ws`, focusing its first window.
    func show(_ ws: String) { focus(windows.first { $0.workspace == ws }?.id ?? "") }
}

let readingState = NSTemporaryDirectory() + "hyprmac-reading-\(getpid())/reading-mode"
let pendingState = ReadingWindows.pendingFile(readingState)
/// Run one move against `omni` with `tracked` in reading mode (and `pending` waiting to float back).
func readingMove(_ omni: FakeOmni, follow: Bool = true, _ move: (FakeOmni) -> Void) -> (tracked: Set<String>, pending: Set<String>) {
    ReadingWindows.afterMove(follow: follow, omni: omni.run, path: readingState, pause: { _ in },
                             place: { omni.placed.append($0.id) }) { move(omni) }
    return (ReadingWindows.load(readingState), ReadingWindows.load(pendingState))
}
func readingCase(_ tracked: Set<String>, _ windows: [ReadingWindows.Live], pending: Set<String> = [], follow: Bool = true,
                 stealsFocus: Bool = false, _ move: (FakeOmni) -> Void) -> (omni: FakeOmni, tracked: Set<String>, pending: Set<String>) {
    ReadingWindows.save(tracked, readingState)
    ReadingWindows.save(pending, pendingState)
    let omni = FakeOmni(windows)
    omni.stealsFocus = stealsFocus
    let r = readingMove(omni, follow: follow, move)
    return (omni, r.tracked, r.pending)
}
/// `workspace`: show `ws`, then float back what waited for it.
func showWorkspace(_ omni: FakeOmni, _ ws: String) -> Set<String> {
    omni.show(ws)
    ReadingWindows.restorePending(omni: omni.run, path: readingState, pause: { _ in }, place: { omni.placed.append($0.id) })
    return ReadingWindows.load(pendingState)
}
typealias W = ReadingWindows.Live

// The store
ReadingWindows.save([], readingState)
expect(ReadingWindows.load(readingState).isEmpty && !FileManager.default.fileExists(atPath: readingState), "reading store: empty means no file")
ReadingWindows.add("ow_A", readingState); ReadingWindows.add("ow_B", maxWidth: 1200, readingState); ReadingWindows.add("ow_A", readingState)
expect(ReadingWindows.load(readingState) == ["ow_A", "ow_B"], "reading store: add keeps one line per window")
expect(ReadingWindows.width("ow_B", readingState) == 1200 && ReadingWindows.width("ow_A", readingState) == 1600,
       "reading store: a given max width is kept, else the default")
ReadingWindows.remove("ow_A", readingState)
expect(ReadingWindows.load(readingState) == ["ow_B"] && ReadingWindows.width("ow_B", readingState) == 1200,
       "reading store: remove drops the window and keeps the others' widths")
ReadingWindows.remove("ow_B", readingState)
expect(!FileManager.default.fileExists(atPath: readingState), "reading store: removing the last window removes the file")

// 1. The reading window moves to a workspace with another app (movetoworkspace follows it): it tiles and stays listed
var rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true, focused: true), W(id: "ow_Y", workspace: "ws2", floating: false)]) {
    $0.move(to: "ws2", follow: true)
}
expect(rc.omni.toggled == ["ow_A"] && rc.omni.mode("ow_A") == "tiling" && rc.tracked == ["ow_A"] && rc.pending.isEmpty,
       "reading mode: moving the reading window to an occupied workspace tiles it and keeps it in reading mode")
expect(rc.omni.focused == "ow_A", "reading mode: movetoworkspace keeps focus on the moved window")

// 2. ...and moved back to its empty workspace, it floats back as the reading column
var r = readingMove(rc.omni, follow: true) { $0.move(to: "ws1", follow: true) }
expect(rc.omni.toggled == ["ow_A", "ow_A"] && rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_A"] && r.tracked == ["ow_A"],
       "reading mode: moving it back to an empty workspace floats it back as the reading column")
expect(rc.omni.focused == "ow_A" && rc.omni.mode("ow_Y") == "tiling", "reading mode: focus stays on it and the other app stays tiled")

// ...even when OmniWM still reports that workspace hidden right after the move
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws2", floating: false, focused: true), W(id: "ow_Y", workspace: "ws2", floating: false)]) { o in
    o.move(to: "ws1", follow: true); o.lagging = "ws1"
}
expect(rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_A"] && rc.pending.isEmpty,
       "reading mode: the workspace a move ends on counts as shown even while OmniWM still reports it hidden")

// 2b. Moved back silently, its workspace is hidden: it floats back when that workspace shows
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws2", floating: false, focused: true), W(id: "ow_Y", workspace: "ws2", floating: false)],
                 follow: false) { $0.move(to: "ws1", follow: false, silentFocus: "ow_Y") }
expect(rc.omni.toggled.isEmpty && rc.omni.placed.isEmpty && rc.pending == ["ow_A"] && rc.omni.focused == "ow_Y",
       "reading mode: moved silently to a hidden empty workspace, it waits there tiled and focus stays put")
expect(showWorkspace(rc.omni, "ws3").contains("ow_A") && rc.omni.toggled.isEmpty, "reading mode: showing another workspace leaves it waiting")
expect(showWorkspace(rc.omni, "ws1").isEmpty && rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_A"]
       && !FileManager.default.fileExists(atPath: pendingState),
       "reading mode: showing its workspace floats it back as the reading column")

// 3. Another app moves into the reading window's workspace, silently and following: it tiles and stays listed
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_B", workspace: "ws2", floating: false, focused: true),
                            W(id: "ow_Z", workspace: "ws2", floating: false)], follow: false, stealsFocus: true) {
    $0.move(to: "ws1", follow: false, silentFocus: "ow_Z")
}
expect(rc.omni.toggled == ["ow_A"] && rc.omni.mode("ow_A") == "tiling" && rc.omni.mode("ow_B") == "tiling" && rc.tracked == ["ow_A"],
       "reading mode: an app moved silently into its workspace tiles it and keeps it in reading mode")
expect(rc.omni.focused == "ow_Z", "reading mode: movetoworkspacesilent leaves focus on the source workspace")
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_B", workspace: "ws2", floating: false, focused: true)],
                 stealsFocus: true) { o in o.move(to: "ws1", follow: true) }
expect(rc.omni.toggled == ["ow_A"] && rc.omni.focused == "ow_B" && rc.omni.calls.contains(["window", "navigate", "ow_B"]) && rc.tracked == ["ow_A"],
       "reading mode: an app followed into its workspace tiles it, and focus is put back on the moved app")

// 4. The app moves back out: silently, the reading window is on screen and floats back at once
r = readingMove(rc.omni, follow: false) { $0.move(to: "ws2", follow: false, silentFocus: "ow_A") }
expect(rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_A"] && r.tracked == ["ow_A"] && r.pending.isEmpty,
       "reading mode: an app moved silently out of its workspace floats it back as the reading column")
expect(rc.omni.focused == "ow_A", "reading mode: focus stays on the source workspace")
// ...following, its workspace is hidden: it floats back once that workspace shows
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: false), W(id: "ow_B", workspace: "ws1", floating: false, focused: true)]) {
    $0.move(to: "ws2", follow: true)
}
expect(rc.omni.toggled.isEmpty && rc.pending == ["ow_A"] && rc.omni.focused == "ow_B", "reading mode: an app followed out of its workspace leaves it waiting")
expect(showWorkspace(rc.omni, "ws1").isEmpty && rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_A"] && rc.omni.focused == "ow_A",
       "reading mode: going back to its workspace floats it back as the reading column")

// ...and with its workspace on another screen, it floats back on the agent's next tick, not mid-move
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: false), W(id: "ow_B", workspace: "ws1", floating: false, focused: true)]) { o in
    o.alsoShown = ["ws1"]; o.move(to: "ws2", follow: true)
}
expect(rc.omni.toggled.isEmpty && rc.pending == ["ow_A"], "reading mode: an app followed off a workspace still on screen leaves it waiting for the tick")
ReadingWindows.restorePending(omni: rc.omni.run, path: readingState, pause: { _ in }, place: { rc.omni.placed.append($0.id) })
expect(rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_A"] && rc.omni.focused == "ow_B" && ReadingWindows.load(pendingState).isEmpty,
       "reading mode: the tick floats it back where it shows, focus stays on the moved app")

// OmniWM hands focus on after the move, so it can rest somewhere else: it is steered back
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_B", workspace: "ws2", floating: false, focused: true),
                            W(id: "ow_Z", workspace: "ws2", floating: false)]) { o in o.move(to: "ws1", follow: true); o.focus("ow_Z") }
expect(rc.omni.focused == "ow_B", "reading mode: movetoworkspace whose focus lagged behind ends on the moved window")
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_B", workspace: "ws2", floating: false, focused: true),
                            W(id: "ow_Z", workspace: "ws2", floating: false)], follow: false) { $0.move(to: "ws1", follow: false) }
expect(rc.omni.focused == "ow_Z", "reading mode: movetoworkspacesilent that lost focus gets it back on the source workspace")

// 5. The reading window moves to an empty workspace: it stays in reading mode as it is
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true, focused: true), W(id: "ow_Y", workspace: "ws3", floating: false)]) {
    $0.move(to: "ws2", follow: true)
}
expect(rc.omni.toggled.isEmpty && rc.omni.placed.isEmpty && rc.omni.mode("ow_A") == "floating" && rc.tracked == ["ow_A"],
       "reading mode: moving the reading window to an empty workspace leaves it floating")

// 6. Two reading windows meet: both tile; they part: both float back (the hidden one when its workspace shows)
rc = readingCase(["ow_A", "ow_C"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_C", workspace: "ws2", floating: true, focused: true)]) {
    $0.move(to: "ws1", follow: true)
}
expect(Set(rc.omni.toggled) == ["ow_A", "ow_C"] && rc.omni.mode("ow_A") == "tiling" && rc.omni.mode("ow_C") == "tiling" && rc.tracked == ["ow_A", "ow_C"],
       "reading mode: two reading windows on one workspace both tile")
r = readingMove(rc.omni, follow: true) { $0.move(to: "ws2", follow: true) }
expect(rc.omni.mode("ow_C") == "floating" && rc.omni.placed == ["ow_C"] && r.pending == ["ow_A"] && rc.omni.focused == "ow_C",
       "reading mode: parted, the moved one floats back and the one left on the hidden workspace waits")
expect(showWorkspace(rc.omni, "ws1").isEmpty && rc.omni.mode("ow_A") == "floating" && rc.omni.placed == ["ow_C", "ow_A"],
       "reading mode: the other floats back when its workspace shows")

// 7. ⌥⇧F off and togglefloating take a window out of reading mode for good
ReadingWindows.save(["ow_A", "ow_C"], readingState); ReadingWindows.save(["ow_A"], pendingState)
let toggleOmni = FakeOmni([W(id: "ow_A", workspace: "ws1", floating: false, focused: true), W(id: "ow_C", workspace: "ws3", floating: true)])
ReadingWindows.forgetFocused(omni: toggleOmni.run, path: readingState)
expect(ReadingWindows.load(readingState) == ["ow_C"] && ReadingWindows.load(pendingState).isEmpty,
       "reading mode: togglefloating forgets the focused reading window, waiting or not")
toggleOmni.focus("ow_none")
ReadingWindows.forgetFocused(omni: toggleOmni.run, path: readingState)
expect(ReadingWindows.load(readingState) == ["ow_C"], "reading mode: togglefloating on another window keeps the list")
toggleOmni.focus("ow_C")
ReadingWindows.forgetFocused(omni: toggleOmni.run, path: readingState)
expect(ReadingWindows.load(readingState).isEmpty, "reading mode: togglefloating forgets a floating reading window")
rc = readingCase(["ow_C"], [W(id: "ow_A", workspace: "ws1", floating: false), W(id: "ow_B", workspace: "ws1", floating: false, focused: true),
                            W(id: "ow_C", workspace: "ws3", floating: true)], follow: false) { $0.move(to: "ws2", follow: false, silentFocus: "ow_A") }
expect(rc.omni.toggled.isEmpty && rc.omni.mode("ow_A") == "tiling", "reading mode: a forgotten window left alone stays tiled")

// 8. Unrelated workspaces and windows floated some other way are never touched, and those windows don't count
rc = readingCase(["ow_A", "ow_C", "ow_D"], [W(id: "ow_A", workspace: "ws1", floating: true, focused: true), W(id: "ow_Y", workspace: "ws2", floating: false),
                                           W(id: "ow_C", workspace: "ws3", floating: true), W(id: "ow_X", workspace: "ws3", floating: false),
                                           W(id: "ow_D", workspace: "ws4", floating: false)]) { $0.move(to: "ws2", follow: true) }
expect(rc.omni.toggled == ["ow_A"] && rc.omni.mode("ow_C") == "floating" && rc.omni.mode("ow_D") == "tiling" && rc.tracked == ["ow_A", "ow_C", "ow_D"],
       "reading mode: reading windows on workspaces the move didn't touch stay as they are")
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_F", workspace: "ws2", floating: true, focused: true)]) {
    $0.move(to: "ws1", follow: true)
}
expect(rc.omni.toggled.isEmpty && rc.omni.mode("ow_A") == "floating" && rc.omni.mode("ow_F") == "floating",
       "reading mode: a dialog or other floating window joining doesn't tile the reading window")
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: false), W(id: "ow_F", workspace: "ws1", floating: true),
                            W(id: "ow_B", workspace: "ws1", floating: false, focused: true)], follow: false) {
    $0.move(to: "ws2", follow: false, silentFocus: "ow_A")
}
expect(rc.omni.toggled == ["ow_A"] && rc.omni.mode("ow_A") == "floating" && rc.omni.mode("ow_F") == "floating",
       "reading mode: left with only a floating window, the reading window floats back and the other is untouched")

// A move that stays on the same workspace does nothing
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_B", workspace: "ws1", floating: false, focused: true)]) {
    $0.move(to: "ws1", follow: true)
}
expect(rc.omni.toggled.isEmpty && rc.omni.mode("ow_A") == "floating" && rc.tracked == ["ow_A"],
       "reading mode: a move to the same workspace leaves the reading window alone")

// Pruning: closed windows go; a tiled one is still in reading mode (it is sharing a workspace)
rc = readingCase(["ow_A", "ow_D", "ow_gone"], [W(id: "ow_A", workspace: "ws3", floating: true), W(id: "ow_D", workspace: "ws1", floating: false),
                                               W(id: "ow_B", workspace: "ws2", floating: false, focused: true)]) { $0.move(to: "ws1", follow: true) }
expect(rc.omni.toggled.isEmpty && rc.omni.mode("ow_D") == "tiling" && rc.tracked == ["ow_A", "ow_D"],
       "reading mode: a closed id is pruned, a tiled one is kept")

// A scratchpad keeps the window on its workspace: no tiling, and a reading window sent there is no longer tracked
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true, focused: true)]) { o in o.windows[0].scratchpad = true }
expect(rc.omni.toggled.isEmpty && rc.omni.mode("ow_A") == "floating" && rc.tracked.isEmpty,
       "reading mode: a reading window sent to a scratchpad stays floating and is forgotten")

// A waiting window that gets company again stops waiting
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: false), W(id: "ow_B", workspace: "ws2", floating: false, focused: true),
                            W(id: "ow_Z", workspace: "ws2", floating: false)], pending: ["ow_A"], follow: false) {
    $0.move(to: "ws1", follow: false, silentFocus: "ow_Z")
}
expect(rc.omni.toggled.isEmpty && rc.pending.isEmpty && rc.omni.mode("ow_A") == "tiling", "reading mode: a waiting window joined by an app stops waiting")

// OmniWM refusing the toggle: nothing counts as changed
rc = readingCase(["ow_A"], [W(id: "ow_A", workspace: "ws1", floating: true), W(id: "ow_B", workspace: "ws2", floating: false, focused: true)]) { o in
    o.failToggle = ["ow_A"]; o.move(to: "ws1", follow: true)
}
expect(rc.omni.mode("ow_A") == "floating" && !rc.omni.calls.contains { $0.contains("navigate") } && rc.tracked == ["ow_A"],
       "reading mode: a refused toggle is not counted as tiled")

// Nothing in reading mode: the move runs with no extra queries
rc = readingCase([], [W(id: "ow_B", workspace: "ws1", floating: false, focused: true)]) { $0.move(to: "ws2", follow: true) }
expect(rc.omni.calls.isEmpty && rc.omni.windows[0].workspace == "ws2", "reading mode: no reading windows means no queries")
try? FileManager.default.removeItem(atPath: (readingState as NSString).deletingLastPathComponent)

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
