import AppKit

// OmniWM's bar covers the macOS menu bar and turns on its auto-hide, but macOS still slides the real menu bar
// down when the pointer reaches the top edge or a tray menu opens, and can leave it out on a screen the
// pointer has left. HyprMac's bar has no background, so that menu bar showed through it.
// While OmniWM runs with auto-hide on, HyprMac makes the real menu bar fully transparent through SkyLight's
// private SLSSetMenuBarInsetAndAlpha (what yabai's `menubar_opacity 0` uses). Its items still open from the
// tray, and a full-screen app's title bar still slides down. macOS undoes it after Mission Control, so it
// is set again every second, and it ends with HyprMac's process, so a crash can't leave the menu bar hidden.

enum NativeMenuBar {
    private typealias Connection = @convention(c) () -> Int32
    private typealias SetAlpha = @convention(c) (Int32, Double, Double, Float) -> Int32

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static let connection = dlsym(skyLight, "SLSMainConnectionID").map { unsafeBitCast($0, to: Connection.self) }
    private static let setAlpha = dlsym(skyLight, "SLSSetMenuBarInsetAndAlpha").map { unsafeBitCast($0, to: SetAlpha.self) }
    private static var hidden = false

    /// Main thread, once a second.
    static func update() {
        let hide = UserDefaults.standard.bool(forKey: "_HIHideMenuBar")
            && !NSRunningApplication.runningApplications(withBundleIdentifier: "com.barut.OmniWM").isEmpty
        guard hide || hidden, let connection, let setAlpha else { return }
        _ = setAlpha(connection(), 0, 1, hide ? 0 : 1)
        if hide != hidden { Log.write(hide ? "menu bar: hidden under OmniWM's bar" : "menu bar: shown again") }
        hidden = hide
    }
}
