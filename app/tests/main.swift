import Foundation

// Run with app/test.sh. Checks the update rules that decide when HyprMac installs itself.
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

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
