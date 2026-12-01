import AppKit
import ApplicationServices

// Focus modes from the bar. HyprMac keeps the macOS menu bar invisible under OmniWM's bar (NativeMenuBar),
// so Apple's Control Center and Focus items can't be clicked, and OmniWM's own Control Center has no Focus
// switch. The bar's `focus` widget opens hyprmac://focus, and HyprMac presses Apple's Control Center item
// and then its Focus tile over Accessibility, so Apple's own Focus list opens: every mode, the timers and
// Focus Settings. Any app can open the link, which only opens that list, so it carries no token.
// The widget lights up while a Focus is on. Apple puts its Focus item in the menu bar only then, unless
// Control Center's Focus setting is "Always Show", in which case the item can't tell and the widget stays plain.

enum Focus {
    private static let controlCenterItem = "com.apple.menuextra.controlcenter"
    private static let focusItem = "com.apple.menuextra.focusmode"
    /// Control Center's Focus tile, whose press opens the Focus list. macOS 27 wraps it in a module group: the
    /// press goes to the group there, since the toggle inside (`controlcenter-focus-modes-compact-2`) may turn
    /// a Focus on. macOS 26 has the tile alone.
    private static let focusTiles = ["module-FocusModes", "controlcenter-focus-modes"]
    private static let alwaysShow = 18      // Control Center's FocusModes value for "Always Show"

    /// hyprmac://focus
    static func handle(_ url: URL) {
        guard url.scheme == "hyprmac", url.host == "focus" else { return }
        let screen = Tray.ClickScreen.underPointer()
        // Like a tray menu, Control Center closes if it opens while HyprMac is the active app.
        Tray.afterSteppingBack { Tray.queue.async { open(from: screen) } }
    }

    /// Tray.queue. Opens Control Center on the clicked screen, then its Focus list.
    private static func open(from screen: Tray.ClickScreen?) {
        guard var item = appleItem(controlCenterItem) else {
            Log.write("focus: no Control Center item in the menu bar")
            return
        }
        var note = ""
        if let s = screen, s.all.count > 1, !Tray.isOn(s, Tray.frame(item)) {
            note = Tray.moveMenuBar(to: s) { appleItem(controlCenterItem).map { Tray.isOn(s, Tray.frame($0)) } ?? false }
            item = appleItem(controlCenterItem) ?? item
        }
        let wasOpen = !controlCenterWindows().isEmpty
        let r = AXUIElementPerformAction(item, kAXPressAction as CFString)
        guard r == .success || r == .cannotComplete else {
            Log.write("focus: Control Center didn't open: \(r.rawValue)\(note)")
            return
        }
        // A second click closes it, as clicking Control Center's menu bar item again does.
        if wasOpen {
            Log.write("focus: closed Control Center\(note)")
            return
        }
        for _ in 0..<20 {   // about a second
            usleep(50_000)
            guard let tile = focusTiles.lazy.compactMap(controlCenterElement).first else { continue }
            let pressed = AXUIElementPerformAction(tile, kAXPressAction as CFString)
            Log.write("focus: \(pressed == .success ? "opened the Focus list" : "Focus tile didn't open: \(pressed.rawValue)")\(note)")
            return
        }
        Log.write("focus: no Focus tile in Control Center\(note)")
    }

    /// What OmniWM was last told, and which OmniWM process: a restarted one forgets it. Tray.queue only.
    private struct Sent: Equatable {
        let on: Bool
        let omni: pid_t
    }
    private static var sent: Sent?

    /// Main thread, once a second: tell the bar's `focus` widget whether a Focus is on (`hyprmac_focus`).
    static func update() {
        Tray.queue.async {
            let omni = NSRunningApplication.runningApplications(withBundleIdentifier: "com.barut.OmniWM").first?.processIdentifier ?? 0
            let now = Sent(on: appleItem(focusItem) != nil && !alwaysShown(), omni: omni)
            guard omni != 0, now != sent else { return }
            if Dispatchers.omniwmctl(["shell", "set", "hyprmac_focus", now.on ? "on" : "off"], quiet: true).ok { sent = now }
        }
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

    /// Control Center's open panel, if any.
    private static func controlCenterWindows() -> [AXUIElement] {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first?.processIdentifier
        else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        return Tray.attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    /// An element of Control Center's open panel by identifier.
    private static func controlCenterElement(_ id: String) -> AXUIElement? {
        controlCenterWindows().lazy.compactMap { find(id, in: $0, depth: 4) }.first
    }

    private static func find(_ id: String, in e: AXUIElement, depth: Int) -> AXUIElement? {
        for child in Tray.children(e) {
            if Tray.attr(child, kAXIdentifierAttribute) as? String == id { return child }
            if depth > 1, let hit = find(id, in: child, depth: depth - 1) { return hit }
        }
        return nil
    }
}
