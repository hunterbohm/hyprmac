-- HyprMac focus: the Focus mode that is on, in OmniWM's bar, with a panel like the Bluetooth and battery panels.
-- The button shows only while a Focus is on (its own symbol and color), so it takes no room otherwise; with
-- Focus off, Control Center's Focus section (bar/control-center-patch.py) lists the modes. The panel lists your
-- modes, and a click switches one on or off. HyprMac reads the modes from macOS and hands them over as the
-- `hyprmac_focus` value; its hyprmac://focus links switch a mode and set up what switching needs.

local look = require("../lib/look")

-- What HyprMac needs before the panel can list or switch modes, and the link that sets it up.
local NEEDS = {
    access = { "lock.fill", "Allow Full Disk Access so HyprMac can read your Focus modes", "hyprmac://focus/access" },
    shortcut = { "plus.circle", "Add HyprMac's Focus shortcut, once, to switch Focus from here", "hyprmac://focus/setup" },
    update = { "arrow.triangle.2.circlepath", "Your Focus modes changed: add HyprMac's Focus shortcut again", "hyprmac://focus/setup" },
}

local function state(ctx)
    local raw = ctx.data.vars and ctx.data.vars.hyprmac_focus
    local ok, s = pcall(json.decode, raw or "")
    if not ok or type(s) ~= "table" then
        return { modes = {}, active = "", on = false, need = "", problem = "" }
    end
    s.modes = s.modes or {}
    for _, m in s.modes do
        if m.id == s.active then
            s.mode = m
        end
    end
    return s
end

local function opener(url: string)
    return function()
        omniwm.open(url)
    end
end

local function link(symbol: string, text: string, url: string, width: number)
    return ui.row{ w = width, gap = 8, pad = 6, radius = look.radius(8), hover = look.hover, onClick = opener(url),
        look.glyph{ name = symbol, w = 16, h = 16, color = "secondaryForeground" },
        look.text{ text = text, size = 13, maxWidth = width - 40, lines = 2 } }
end

local function modeRow(m, on: boolean, width: number)
    local text = { gap = 3, center = false, grow = 1,
        look.text{ text = m.name, size = 13, weight = if on then "medium" else nil, maxWidth = width - 72 } }
    if on then
        text[#text + 1] = look.text{ text = "On", size = 11, color = "secondaryForeground" }
    end
    return ui.row{ w = width - 24, gap = 10, pad = 4, radius = look.radius(8), hover = look.hover,
        onClick = opener("hyprmac://focus/toggle/" .. m.id),
        ui.stack{ w = 30, h = 30, radius = look.radius(15), fill = if on then m.tint else "foreground/0.08",
            look.glyph{ name = m.symbol, w = 15, h = 15, color = if on then "#FFFFFF" else "secondaryForeground" } },
        ui.column(text) }
end

function popout(ctx)
    local width = look.width
    local s = state(ctx)
    local panel = { w = width + 28, look.heading("Focus", width) }
    local need = NEEDS[s.need]
    if need then
        panel[#panel + 1] = link(need[1], need[2], need[3], width)
    end
    if s.problem ~= "" then
        panel[#panel + 1] = look.group{ w = width,
            look.text{ text = s.problem, size = 13, color = "secondaryForeground", maxWidth = width - 24, lines = 3 } }
    end
    if #s.modes > 0 then
        local group = { w = width, gap = 2 }
        for _, m in s.modes do
            group[#group + 1] = modeRow(m, m.id == s.active, width)
        end
        panel[#panel + 1] = look.group(group)
    end
    panel[#panel + 1] = link("gearshape", "Focus Settings…", "hyprmac://focus/settings", width)
    return look.panel(ctx, panel)
end

function render(ctx)
    local s = state(ctx)
    if not s.mode and not s.on then
        return ui.box{ w = 0, h = 0 }
    end
    -- A Focus the files don't name (one a schedule turned on) shows a filled moon.
    local symbol, color = "moon.fill", "accent"
    if s.mode then
        symbol, color = s.mode.symbol, s.mode.tint
    end
    return look.bar(ctx, {
        help = if s.mode then s.mode.name .. " Focus is on" else "A Focus is on",
        onClick = ui.popout,
        look.glyph{ name = symbol, size = look.px(ctx, "symbol"), color = color },
    })
end
