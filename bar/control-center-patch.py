#!/usr/bin/env python3
"""Add a Focus section to OmniWM's Control Center, under its Dark Mode switch.

usage: control-center-patch.py <widgets/control-center/init.luau from `omniwmctl shell eject control-center`>

HyprMac's focus button shows in the bar only while a Focus is on, so it takes no room otherwise. Control
Center is where macOS keeps Focus next to Dark Mode, so this edits OmniWM's own Control Center widget, copied
into your config by OmniWM's eject command, to add a Focus row there: it names the mode that is on, and a click
opens your modes to switch one on or off. HyprMac hands the modes over as the `hyprmac_focus` value (JSON from
app/Sources/Focus.swift), and its hyprmac://focus links switch a mode and set up what switching needs.
Exits 1, changing nothing, when the widget no longer has the lines this expects.
"""
import sys

MARK = "-- HyprMac:"

HELPER = """-- HyprMac: Focus in Control Center, under Dark Mode as in macOS (bar/control-center-patch.py). The bar's
-- focus button shows only while a Focus is on, so this is where you turn one on.
local HYPRMAC_FOCUS_NEEDS = {
    access = { "lock.fill", "Allow Full Disk Access so HyprMac can read your Focus modes", "hyprmac://focus/access" },
    shortcut = { "plus.circle", "Add HyprMac's Focus shortcut, once, to switch Focus from here", "hyprmac://focus/setup" },
    update = { "arrow.triangle.2.circlepath", "Your Focus modes changed: add HyprMac's Focus shortcut again", "hyprmac://focus/setup" },
}

local function hyprmacOpen(url: string)
    return function()
        omniwm.open(url)
    end
end

local function hyprmacLink(symbol: string, text: string, url: string)
    return ui.row{ w = INNER, gap = 8, pad = 2, radius = look.radius(8), hover = look.hover, onClick = hyprmacOpen(url),
        look.glyph{ name = symbol, w = 16, h = 16, color = "secondaryForeground" },
        look.text{ text = text, size = 13, maxWidth = INNER - 30, lines = 2 } }
end

local function hyprmacFocus(ctx)
    local raw = ctx.data.vars and ctx.data.vars.hyprmac_focus
    local ok, s = pcall(json.decode, raw or "")
    if not ok or type(s) ~= "table" then
        s = {}
    end
    local modes = if type(s.modes) == "table" then s.modes else {}
    local active = nil
    for _, m in modes do
        if m.id == s.active then
            active = m
        end
    end
    local open = ctx.state.hyprmacFocusOpen == true
    local status = if active then active.name elseif s.on then omniwm.l10n("On") else omniwm.l10n("Off")
    local props = { gap = 8, center = false,
        ui.row{ w = INNER, gap = 8, hover = look.hover,
            onClick = function(owner)
                owner.state.hyprmacFocusOpen = not open
            end,
            look.glyph{ name = if active then active.symbol elseif s.on then "moon.fill" else "moon", w = 22, h = 16,
                color = if active then active.tint elseif s.on then "accent" else "secondaryForeground" },
            look.text{ text = "Focus", size = 13, grow = 1 },
            look.text{ text = status, size = 13, color = "secondaryForeground" },
            look.glyph{ name = if open then "chevron.down" else "chevron.right", w = 10, h = 10,
                color = "secondaryForeground" } } }
    if open then
        local need = HYPRMAC_FOCUS_NEEDS[s.need or ""]
        if need then
            props[#props + 1] = hyprmacLink(need[1], need[2], need[3])
        end
        if type(s.problem) == "string" and s.problem ~= "" then
            props[#props + 1] = look.text{ text = s.problem, size = 12, color = "secondaryForeground",
                maxWidth = INNER, lines = 3 }
        end
        for _, m in modes do
            local on = active ~= nil and m.id == active.id
            local row = { w = INNER, gap = 10, pad = 2, radius = look.radius(8), hover = look.hover,
                onClick = hyprmacOpen("hyprmac://focus/toggle/" .. m.id),
                ui.stack{ w = 26, h = 26, radius = look.radius(13), fill = if on then m.tint else "foreground/0.08",
                    look.glyph{ name = m.symbol, w = 13, h = 13, color = if on then "#FFFFFF" else "secondaryForeground" } },
                look.text{ text = m.name, size = 13, grow = 1, weight = if on then "medium" else nil } }
            if on then
                row[#row + 1] = look.text{ text = omniwm.l10n("On"), size = 12, color = "secondaryForeground" }
            end
            props[#props + 1] = ui.row(row)
        end
        props[#props + 1] = hyprmacLink("gearshape", "Focus Settings…", "hyprmac://focus/settings")
    end
    return card(props)
end

local function overview(ctx)"""

EDITS = [
    ("local function overview(ctx)", HELPER),
    ("    local charge = battery.model(ctx)\n",
     "    rows[#rows + 1] = hyprmacFocus(ctx)\n    local charge = battery.model(ctx)\n"),
]


def main(path: str) -> int:
    with open(path, encoding="utf-8") as f:
        text = f.read()
    if MARK in text:
        return 0
    for old, _ in EDITS:
        if text.count(old) != 1:
            print(f"control-center-patch: expected one {old.strip()[:60]!r} in {path}", file=sys.stderr)
            return 1
    for old, new in EDITS:
        text = text.replace(old, new)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]) if len(sys.argv) == 2 else 2)
