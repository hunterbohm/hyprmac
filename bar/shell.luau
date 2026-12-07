-- HyprMac bar layout (installed by HyprMac; delete this file to get OmniWM's own layout back).
-- OmniWM's full-width bar covers the macOS menu bar, so HyprMac's `tray` widget shows your menu bar apps
-- in it, next to the volume and Wi-Fi.
return {
    profiles = {
        default = {
            -- No window title in the middle: it crowds the tray and sits under the MacBook's notch.
            center = {},
            trailing = {
                "media", "notifications", "tray", "volume", "wifi", "battery-details",
                -- Focus shows only while one is on; Light/Dark and turning Focus on are in Control Center.
                "focus", "control-center", "system-stats", "clock",
            },
            workspaceBar = {
                -- No blurred strip behind the bar, like the macOS menu bar.
                transparentBackground = true,
                -- Out of the way while a video or app is full screen.
                hideInNativeFullscreen = true,
                -- Workspaces with no windows take no room, which leaves space for the tray on the MacBook screen.
                hideEmptyWorkspaces = true,
            },
        },
    },
}
