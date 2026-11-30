import AppKit

// Light and Dark mode from the bar. OmniWM's bar covers the macOS menu bar and its Control Center has no
// appearance switch, so HyprMac's `appearance` widget opens hyprmac://appearance/toggle (or /light, /dark).
// It flips the same setting as System Settings > Appearance through SkyLight's private
// SLSSetAppearanceThemeLegacy: AppleScript's System Events route needs an Automation prompt first.
// Any app can open the link, which only switches the theme, so it carries no token.

enum Appearance {
    private typealias Get = @convention(c) () -> Bool
    private typealias Set = @convention(c) (Bool) -> Void

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static let getDark = dlsym(skyLight, "SLSGetAppearanceThemeLegacy").map { unsafeBitCast($0, to: Get.self) }
    private static let setDark = dlsym(skyLight, "SLSSetAppearanceThemeLegacy").map { unsafeBitCast($0, to: Set.self) }

    /// hyprmac://appearance/toggle, hyprmac://appearance/light, hyprmac://appearance/dark
    static func handle(_ url: URL) {
        guard url.scheme == "hyprmac", url.host == "appearance" else { return }
        guard let getDark, let setDark else {
            Log.write("appearance: SkyLight's appearance calls are missing on this macOS")
            return
        }
        let dark: Bool
        switch url.path {
        case "/dark": dark = true
        case "/light": dark = false
        default: dark = !getDark()
        }
        // Opening the link made HyprMac the active app; hand that back so focus stays where it was.
        Tray.afterSteppingBack {
            setDark(dark)
            Log.write("appearance: \(dark ? "dark" : "light")")
        }
    }
}
