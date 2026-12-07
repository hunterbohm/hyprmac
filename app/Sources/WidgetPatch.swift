import Foundation

// Some of OmniWM's own bar widgets need HyprMac's edits: the notifications panel (Clear All on macOS 26, a
// refresh trigger) and Control Center (a Focus section, since the bar shows Focus only while one is on).
// OmniWM's widgets are GPL, so they are never copied into this repo: `omniwmctl shell eject` copies one into
// the user's config and a bar/<widget>-patch.py script edits that copy. A copy goes stale when OmniWM updates
// (OmniWM 0.9 stopped the 0.8 notifications copy with "lib/skin.luau:46: attempt to index nil with 'data'"),
// so the marker file holds the OmniWM version the copy came from, and the agent makes a fresh copy when the
// installed version differs.

final class WidgetPatch {
    static let notifications = WidgetPatch("notifications")
    static let controlCenter = WidgetPatch("control-center")
    static let all = [notifications, controlCenter]

    let widget: String
    var dir: String { Paths.shellWidgets + "/" + widget }
    /// Present when HyprMac patched the widget; it holds the OmniWM version the patch was made against.
    var marker: String { dir + "/.hyprmac" }
    var script: String { Paths.shareDir + "/\(widget)-patch.py" }
    /// The OmniWM version the patch script failed on, so the agent doesn't retry it every minute.
    private var failedVersion: String?
    /// The last failure logged, so a failure that repeats every minute is logged once.
    private var loggedFailure: String?

    private init(_ widget: String) { self.widget = widget }

    private static let queue = DispatchQueue(label: "hyprmac.widget-patch")
    private static var timer: DispatchSourceTimer?

    /// Checks once a minute that every patched widget came from the installed OmniWM.
    static func startWatching() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 60, leeway: .seconds(5))
        t.setEventHandler { all.forEach { $0.check() } }
        t.resume()
        timer = t
    }

    private func check() {
        switch apply(force: false) {
        case .patched(let version):
            loggedFailure = nil
            Log.write("\(widget): patched OmniWM \(version)'s widget again")
        case .failed(let version, let why):
            if let version { failedVersion = version }
            if !why.isEmpty && why != loggedFailure { Log.write("\(widget): couldn't patch OmniWM's widget: \(why)") }
            if !why.isEmpty { loggedFailure = why }
        case .current, .usersOwn: break
        }
    }

    enum Result {
        case current, usersOwn
        case patched(version: String)
        /// `version` is set when the patch script itself failed (that OmniWM's widget lacks the lines it edits).
        case failed(version: String?, why: String)
    }

    /// Copies OmniWM's widget into the config and patches it, unless the copy there already came from the
    /// installed OmniWM (`force` skips that check). A widget without HyprMac's marker is the user's own and stays
    /// as it is. When patching fails the folder is removed, so OmniWM's own widget shows.
    func apply(force: Bool) -> Result {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir) && !fm.fileExists(atPath: marker) { return .usersOwn }
        let reply = Dispatchers.omniwmctl(["version"], quiet: true)
        let version = reply.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reply.ok, !version.isEmpty else { return .failed(version: nil, why: "omniwmctl version: \(version)") }
        if !force {
            if version == failedVersion { return .failed(version: version, why: "") }
            let patchedFor = (try? String(contentsOfFile: marker, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if patchedFor == version && fm.fileExists(atPath: dir + "/init.luau") { return .current }
        }
        guard fm.fileExists(atPath: script) else {
            return .failed(version: nil, why: "\(script) is missing; run install.sh")
        }
        try? fm.removeItem(atPath: dir)
        let eject = Dispatchers.omniwmctl(["shell", "eject", widget], quiet: true)
        guard eject.ok else {
            try? fm.removeItem(atPath: dir)
            return .failed(version: nil, why: "omniwmctl shell eject \(widget): \(eject.output)")
        }
        let (status, output) = Updater.capture("/usr/bin/python3", ["-I", script, dir + "/init.luau"])
        guard status == 0, (try? version.write(toFile: marker, atomically: true, encoding: .utf8)) != nil else {
            try? fm.removeItem(atPath: dir)
            return .failed(version: version, why: output)
        }
        return .patched(version: version)
    }
}
