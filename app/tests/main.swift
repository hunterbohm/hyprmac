import Foundation

// Run with app/test.sh. Checks the update rules that decide when HyprMac installs itself, how it reads Focus, and
// how it reads and writes OmniWM's settings.luau.
// main.swift is not compiled here, so the one thing the other files expect from it is declared below.
let hyprmacVersion = "0.2.0"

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

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
