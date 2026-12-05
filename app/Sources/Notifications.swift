import Foundation

// Keeping OmniWM's notifications panel current. The panel is meant to re-read notifications when their
// database changes, but its file watch misses the changes (seen on macOS 26.5 and 26.6), so the bar kept
// showing notifications that were already gone and missed new ones. HyprMac checks the database files every
// two seconds and asks the patched panel to re-read (its `trigger` in bar/notifications-patch.py) when they
// change. Clearing is the panel's own job: on macOS 26 it hides cleared notifications in the bar.
//
// The patched panel is a copy of OmniWM's own widget, so it goes stale when OmniWM updates: OmniWM 0.9 stopped
// it with "lib/skin.luau:46: attempt to index nil with 'data'" and showed a warning in the bar. The marker file
// holds the OmniWM version the copy came from, and HyprMac makes a fresh copy when the installed version differs.

enum Notifications {
    private static let queue = DispatchQueue(label: "hyprmac.notifications")
    private static var timer: DispatchSourceTimer?
    private static var versionTimer: DispatchSourceTimer?
    private static var lastStamp: [String]?
    /// The OmniWM version the patch script failed on, so the agent doesn't retry it every minute.
    private static var failedVersion: String?
    /// The last failure logged, so a failure that repeats every minute is logged once.
    private static var loggedFailure: String?

    static func startWatching() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        t.setEventHandler {
            let stamp = [Paths.notificationDatabase, Paths.notificationDatabase + "-wal"].map { path -> String in
                var s = stat()
                guard stat(path, &s) == 0 else { return "-" }
                return "\(s.st_ino) \(s.st_size) \(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec)"
            }
            defer { lastStamp = stamp }
            if let last = lastStamp, last != stamp { refreshBar() }
        }
        t.resume()
        timer = t

        let v = DispatchSource.makeTimerSource(queue: queue)
        v.schedule(deadline: .now(), repeating: 60, leeway: .seconds(5))
        v.setEventHandler {
            switch patchWidget(force: false) {
            case .patched(let version):
                loggedFailure = nil
                Log.write("notifications: patched OmniWM \(version)'s widget again")
            case .failed(let version, let why):
                if let version { failedVersion = version }
                if !why.isEmpty && why != loggedFailure { Log.write("notifications: couldn't patch OmniWM's widget: \(why)") }
                if !why.isEmpty { loggedFailure = why }
            case .current, .usersOwn: break
            }
        }
        v.resume()
        versionTimer = v
    }

    enum PatchResult {
        case current, usersOwn
        case patched(version: String)
        /// `version` is set when the patch script itself failed (that OmniWM's widget lacks the lines it edits).
        case failed(version: String?, why: String)
    }

    /// Copies OmniWM's notifications widget into the config and patches it, unless the copy there already came
    /// from the installed OmniWM (`force` skips that check). A widget without HyprMac's marker is the user's own and
    /// stays as it is. When patching fails the folder is removed, so OmniWM's own panel shows.
    static func patchWidget(force: Bool) -> PatchResult {
        let fm = FileManager.default
        let dir = Paths.notificationsWidget
        if fm.fileExists(atPath: dir) && !fm.fileExists(atPath: Paths.patchedNotificationsMarker) { return .usersOwn }
        let reply = Dispatchers.omniwmctl(["version"], quiet: true)
        let version = reply.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reply.ok, !version.isEmpty else { return .failed(version: nil, why: "omniwmctl version: \(version)") }
        if !force {
            if version == failedVersion { return .failed(version: version, why: "") }
            let patchedFor = (try? String(contentsOfFile: Paths.patchedNotificationsMarker, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if patchedFor == version && fm.fileExists(atPath: dir + "/init.luau") { return .current }
        }
        guard fm.fileExists(atPath: Paths.notificationsPatchScript) else {
            return .failed(version: nil, why: "\(Paths.notificationsPatchScript) is missing; run install.sh")
        }
        try? fm.removeItem(atPath: dir)
        let eject = Dispatchers.omniwmctl(["shell", "eject", "notifications"], quiet: true)
        guard eject.ok else {
            try? fm.removeItem(atPath: dir)
            return .failed(version: nil, why: "omniwmctl shell eject notifications: \(eject.output)")
        }
        let (status, output) = Updater.capture("/usr/bin/python3", ["-I", Paths.notificationsPatchScript, dir + "/init.luau"])
        guard status == 0, (try? version.write(toFile: Paths.patchedNotificationsMarker, atomically: true, encoding: .utf8)) != nil else {
            try? fm.removeItem(atPath: dir)
            return .failed(version: version, why: output)
        }
        return .patched(version: version)
    }

    /// Asks the patched panel to re-read. An unpatched panel has no trigger to receive it.
    private static func refreshBar() {
        guard FileManager.default.fileExists(atPath: Paths.patchedNotificationsMarker) else { return }
        Dispatchers.omniwmctl(["shell", "trigger", "notifications", "hyprmac-refresh"], quiet: true)
    }
}
